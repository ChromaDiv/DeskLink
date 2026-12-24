import CoreMedia
import Foundation

/// The host's messages: [u32 length][u8 type][payload], big endian. See host/desklink-stream.c.
struct Reader { // bounds-checked: the other side may be a newer version, or misbehave
    let d: UnsafeRawBufferPointer
    var i = 0
    init(_ d: UnsafeRawBufferPointer) { self.d = d }
    var left: Int { d.count - i }
    mutating func u8() -> Int? { guard left >= 1 else { return nil }; defer { i += 1 }; return Int(d[i]) }
    mutating func u16() -> Int? { guard left >= 2 else { return nil }; defer { i += 2 }; return Int(d[i]) << 8 | Int(d[i + 1]) }
    mutating func u32() -> Int? { guard let a = u16(), let b = u16() else { return nil }; return a << 16 | b }
    mutating func rect(in size: CGSize) -> PixelRect? {
        guard let x = u16(), let y = u16(), let w = u16(), let h = u16(), w > 0, h > 0,
              x + w <= Int(size.width), y + h <= Int(size.height) else { return nil }
        return PixelRect(x: x, y: y, w: w, h: h)
    }
}

struct PixelRect: Equatable { var x, y, w, h: Int }

func be16(_ v: Int) -> [UInt8] { [UInt8(truncatingIfNeeded: v >> 8), UInt8(truncatingIfNeeded: v)] }
func be32(_ v: Int) -> [UInt8] { be16(v >> 16) + be16(v) }

func packet(_ type: Character, _ body: [UInt8] = []) -> Data { Data(be32(body.count) + [type.asciiValue!] + body) }
func packet(_ type: Character, _ body: Data) -> Data { Data(be32(body.count) + [type.asciiValue!]) + body }

/// Splits an Annex-B stream at its start codes.
func nalUnits(_ d: Data) -> [Data] {
    let b = [UInt8](d)
    var starts: [(code: Int, body: Int)] = []
    var i = 0
    while i + 2 < b.count {
        if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
            starts.append((i > 0 && b[i - 1] == 0 ? i - 1 : i, i + 3)); i += 3
        } else { i += 1 }
    }
    return starts.indices.map { k in Data(b[starts[k].body ..< (k + 1 < starts.count ? starts[k + 1].code : b.count)]) }
}

private func nalType(_ n: Data) -> UInt8 { (n.first ?? 0) & 0x1F }

/// H.264 parameter sets → format description.
func videoFormat(_ nals: [Data]) -> CMVideoFormatDescription? {
    guard let sps = nals.first(where: { nalType($0) == 7 }), let pps = nals.first(where: { nalType($0) == 8 }) else { return nil }
    var fmt: CMVideoFormatDescription?
    [UInt8](sps).withUnsafeBufferPointer { s in
        [UInt8](pps).withUnsafeBufferPointer { p in
            _ = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: nil, parameterSetCount: 2, parameterSetPointers: [s.baseAddress!, p.baseAddress!],
                parameterSetSizes: [s.count, p.count], nalUnitHeaderLength: 4, formatDescriptionOut: &fmt)
        }
    }
    return fmt
}

/// The picture's NAL units in the length-prefixed form VideoToolbox wants.
func sampleBuffer(_ nals: [Data], _ format: CMVideoFormatDescription) -> CMSampleBuffer? {
    var data = Data()
    for n in nals where ![7, 8, 9].contains(nalType(n)) && !n.isEmpty { data.append(contentsOf: be32(n.count)); data.append(n) }
    var block: CMBlockBuffer?
    let n = data.count
    guard n > 0, CMBlockBufferCreateWithMemoryBlock(
        allocator: nil, memoryBlock: nil, blockLength: n, blockAllocator: nil, customBlockSource: nil,
        offsetToData: 0, dataLength: n, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, let block else { return nil }
    data.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: n) }
    var sb: CMSampleBuffer?, size = n
    CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0,
                              sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sb)
    return sb
}

/// Mac virtual key → X11 keycode (Linux evdev code + 8): the same physical key, so the remote layout decides the letter.
let xKeycode: [UInt16: Int] = {
    var m: [UInt16: Int] = [:]
    func row(_ mac: [UInt16], _ evdev: Int) { for (i, k) in mac.enumerated() { m[k] = evdev + i + 8 } }
    row([53, 18, 19, 20, 21, 23, 22, 26, 28, 25, 29, 27, 24, 51, 48], 1)      // esc 1…0 - = backspace tab
    row([12, 13, 14, 15, 17, 16, 32, 34, 31, 35, 33, 30, 36, 59], 16)         // q…] enter left-ctrl
    row([0, 1, 2, 3, 5, 4, 38, 40, 37, 41, 39, 50, 56, 42], 30)               // a…' ` left-shift backslash
    row([6, 7, 8, 9, 11, 45, 46, 43, 47, 44, 60, 67, 58, 49, 57], 44)         // z…/ right-shift kp* left-alt space caps
    row([122, 120, 99, 118, 96, 97, 98, 100, 101, 109], 59)                   // f1…f10
    row([89, 91, 92, 78, 86, 87, 88, 69, 83, 84, 85, 82, 65], 71)             // keypad
    m[10] = 86 + 8; m[103] = 87 + 8; m[111] = 88 + 8                          // ISO key, f11, f12
    m[76] = 96 + 8; m[62] = 97 + 8; m[75] = 98 + 8; m[61] = 100 + 8           // kp enter, right ctrl, kp /, right alt
    m[115] = 102 + 8; m[126] = 103 + 8; m[116] = 104 + 8; m[123] = 105 + 8; m[124] = 106 + 8 // home up pgup left right
    m[119] = 107 + 8; m[125] = 108 + 8; m[121] = 109 + 8; m[114] = 110 + 8; m[117] = 111 + 8 // end down pgdn insert delete
    m[55] = 125 + 8; m[54] = 126 + 8                                          // command keys: super
    m[105] = 183 + 8; m[107] = 70 + 8; m[113] = 119 + 8                       // f13 f14(scroll lock) f15(pause)
    m[81] = 117 + 8                                                           // kp =
    return m
}()
