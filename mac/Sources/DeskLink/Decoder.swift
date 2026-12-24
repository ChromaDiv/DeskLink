import CoreMedia
import VideoToolbox

/// Hardware H.264/HEVC decoding, one frame at a time: `decode` returns once the frame is decoded,
/// with no reordering or display queue in between (the stream has no B-frames).
final class Decoder {
    private var session: VTDecompressionSession?
    var onFrame: ((CVPixelBuffer) -> Void)?

    func configure(_ format: CMVideoFormatDescription) {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        // BGRA in IOSurfaces: a layer can show them directly, with no copy or conversion on the main thread.
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        let spec: [CFString: Any] = [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true]
        var s: VTDecompressionSession?
        guard VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: spec as CFDictionary,
                                           imageBufferAttributes: attrs as CFDictionary, outputCallback: nil,
                                           decompressionSessionOut: &s) == noErr, let s else { return }
        VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        session = s
    }

    /// Decodes synchronously; false when the session is gone or broken (then reconfigure and wait for a keyframe).
    func decode(_ sample: CMSampleBuffer) -> Bool {
        guard let session else { return false }
        var ok = false
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { [weak self] st, _, image, _, _ in
            guard st == noErr, let image else { return }
            ok = true
            self?.onFrame?(image)
        }
        return status == noErr && ok
    }

    deinit { if let session { VTDecompressionSessionInvalidate(session) } }
}
