import Foundation

/// The pointer the far end wants shown: BGRA, colours multiplied by the opacity. Empty = none.
public struct PointerShape: Equatable, Sendable {
    public let width, height: Int, pixels: [UInt8]
    public var hotX, hotY: Int
    public init(width: Int, height: Int, hotX: Int, hotY: Int, pixels: [UInt8]) { self.width = width; self.height = height; self.hotX = hotX; self.hotY = hotY; self.pixels = pixels }
    /// 256 across is the largest any of these servers makes; more is no pointer.
    static let most = 512
}

/// The messages of a Mac's Screen Sharing, as they go over the wire. Everything big-endian. `RFBClient` drives them.
enum Apple {
    /// Encodings a Mac alone knows.
    enum Enc { static let media: Int32 = 1010, place: Int32 = 1100, layouts: Int32 = 1101, key: Int32 = 1103, cursor: Int32 = 1104, layout: Int32 = 1105, keysyms: Int32 = 1107, input: Int32 = 1109, model: Int32 = 1110, zlib: Int32 = 6 }
    /// The Mac sends the first picture encoding of the list it can make; without 1101 no layouts come.
    static let standard: [Int32] = [16, Enc.zlib, 1, 0, Enc.cursor, Enc.place, Enc.layout, Enc.input, Enc.keysyms, Enc.model, -239, -223, Enc.layouts]

    private static func be(_ v: Int, _ n: Int) -> [UInt8] { (0..<n).reversed().map { UInt8(truncatingIfNeeded: v >> (8 * $0)) } }
    static func be16(_ v: Int) -> [UInt8] { be(v, 2) }
    static func be32(_ v: Int) -> [UInt8] { be(v, 4) }

    /// Who is looking: numbers that are the same for everybody, never this Mac's own. The bits say which messages we read.
    static let viewer: [UInt8] = {
        var bits = [UInt8](repeating: 0, count: 32)
        for m in [0, 2, 3, 20, 31] { bits[m / 8] |= 0x80 >> (m % 8) }
        var m: [UInt8] = [0x21, 0]
        m += be16(62); m += be16(1)
        for v in [2, 7, 1, 0, 27, 2, 1] { m += be32(v) }
        return m + bits
    }()
    /// Everything encrypted, not the typing alone.
    static let encrypt: [UInt8] = [0x12, 0, 0, 1, 0, 1, 0, 1, 0, 0, 0, 1]
    static let encrypted: [UInt8] = [0x12, 0, 0, 2, 0, 1, 0, 0]
    /// Mouse and keys from here; the Mac's own go on working.
    static let control: [UInt8] = [0x0A, 0, 0, 1]
    static func encodings(_ list: [Int32]) -> [UInt8] { [2, 0] + be16(list.count) + list.flatMap { be32(Int($0)) } }
    static let pixels: [UInt8] = [0, 0, 0, 0, 32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0]
    /// Say when something is copied over there.
    static let watchClipboard: [UInt8] = [0x15, 0, 0, 1, 0, 0, 0, 0]
    static let askClipboard: [UInt8] = [0x0B, 0, 0, 0, 0, 0, 0, 0]
    /// From now on changes come by themselves: no round trip for each picture.
    static func automatic(_ w: Int, _ h: Int) -> [UInt8] { [9, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0] + be16(w) + be16(h) }

    /// Someone else is at the Mac: its question, and ours to look on with them. Nil = it offers neither of the two.
    static func sessionAnswer(_ mask: Int) -> [UInt8]? {
        guard let choice = mask & 2 != 0 ? 1 : mask & 1 != 0 ? 0 : nil else { return nil }       // share; else ask them
        let name = Array("viewer".utf8)
        return be16(72) + be16(1) + [0, 0, 0, 0, UInt8(choice), 0] + name + [UInt8](repeating: 0, count: 64 - name.count)
    }

    /// The displays: the size in pixels. A layout longer than 25 displays or shorter than it says is none.
    struct Layout: Equatable { let width, height: Int, display: Int, body: [UInt8] }
    static func layout(_ b: [UInt8]) throws -> Layout {
        guard b.count >= 20 else { throw RFBError("display layout") }
        func u16(_ o: Int) -> Int { Int(b[o]) << 8 | Int(b[o + 1]) }
        guard u16(18) <= 25, b.count >= 20 + u16(18) * 56 else { throw RFBError("display layout") }
        return Layout(width: u16(6), height: u16(8), display: u16(10) << 16 | u16(12), body: b)
    }

    /// Text in the Mac's own form: every language, unlike VNC's Latin-1.
    static func clipboard(_ s: String) -> [UInt8] {
        let type = Array("public.utf8-plain-text".utf8), text = Array(s.utf8)
        let list = be32(1) + be32(type.count) + type + be32(0) + be32(0) + be32(text.count) + text, z = stored(list)
        return [0x1F, 0, 0, 0, 0, 0, 0, 0] + be32(list.count) + be32(z.count) + z
    }
    /// A zlib stream that only wraps, ended by a flush as the Mac's own are.
    static func stored(_ d: [UInt8]) -> [UInt8] {
        var o: [UInt8] = [0x78, 1], at = 0; o.reserveCapacity(d.count + d.count / 60_000 * 5 + 16)
        while at < d.count { let n = min(65_535, d.count - at); o += [0, UInt8(n & 255), UInt8(n >> 8), UInt8(~n & 255), UInt8(~n >> 8 & 255)]; o += d[at..<(at + n)]; at += n }
        return o + [0, 0, 0, 0xFF, 0xFF]
    }
    /// The text among what was copied, nil when there is none. `b` = the unpacked list.
    static func text(_ b: UnsafeBufferPointer<UInt8>) -> String? {
        var at = 0, wide: String?
        func n32() -> Int? { guard at + 4 <= b.count else { return nil }; defer { at += 4 }; return (0..<4).reduce(0) { $0 << 8 | Int(b[at + $1]) } }
        func bytes() -> UnsafeBufferPointer<UInt8>? { guard let n = n32(), n <= b.count - at else { return nil }; defer { at += n }; return UnsafeBufferPointer(rebasing: b[at..<(at + n)]) }
        while at < b.count {                                     // item after item, each a list of its forms
            guard let forms = n32(), forms <= 1000 else { return wide }
            for _ in 0..<forms {
                guard let type = bytes(), n32() != nil, let tags = n32(), tags <= 100 else { return wide }
                for _ in 0..<tags { guard bytes() != nil, bytes() != nil else { return wide } }
                guard let data = bytes() else { return wide }
                if type.elementsEqual("public.utf8-plain-text".utf8) { return String(decoding: data, as: UTF8.self) }
                if type.elementsEqual("public.utf16-plain-text".utf8), wide == nil { wide = String(decoding: stride(from: 0, to: data.count & ~1, by: 2).map { UInt16(data[$0]) << 8 | UInt16(data[$0 + 1]) }, as: UTF16.self) }
            }
        }
        return wide
    }
    /// Colours, then the opacity of each pixel. Nil when it is not the size it says.
    static func pointer(_ r: Rect, _ b: UnsafeBufferPointer<UInt8>) -> PointerShape? {
        guard b.count == r.area * 5 else { return nil }
        var px = [UInt8](repeating: 0, count: r.area * 4)
        for i in 0..<r.area { let a = b[r.area * 4 + i]; for k in 0..<3 { px[i * 4 + k] = min(b[i * 4 + k], a) }; px[i * 4 + 3] = a }
        return PointerShape(width: r.w, height: r.h, hotX: r.x, hotY: r.y, pixels: px)
    }
}

/// High Performance: what to offer the Mac, and the size its video will have.
public struct VideoPlan: Sendable { public let number: Int, offer: MediaOffer, width, height: Int }

/// A trackpad's scroll as the Mac that made it saw it: another Mac scrolls just as smoothly.
public struct Scroll: Sendable {
    public var lineX, lineY: Int, x, y: Double, phase, momentum: Int, precise, natural: Bool
    public init(lineX: Int, lineY: Int, x: Double, y: Double, phase: Int, momentum: Int, precise: Bool, natural: Bool) {
        self.lineX = lineX; self.lineY = lineY; self.x = x; self.y = y; self.phase = phase; self.momentum = momentum; self.precise = precise; self.natural = natural
    }
    func message(at px: Int, _ py: Int) -> [UInt8] {
        func s16(_ v: Int) -> [UInt8] { Apple.be16(max(-32768, min(32767, v)) & 0xFFFF) }
        func s32(_ v: Double) -> [UInt8] { Apple.be32(Int(UInt32(bitPattern: Int32(max(-2e9, min(2e9, v.isFinite ? v.rounded() : 0)))))) }
        // The middle three are lines in 1/65536; a line is ten points.
        let midX: Double = precise ? x * 6553.6 : Double(lineX) * 65536, midY: Double = precise ? y * 6553.6 : Double(lineY) * 65536
        let flags: Int = (precise ? 2 : 0) | (natural ? 4 : 0)
        var m: [UInt8] = [0x17, 0]
        for v in [54, 1, 11] { m += Apple.be16(v) }
        for v in [lineX, lineY, 0] { m += s16(v) }
        for v in [midX, midY, 0, x, y, 0] { m += s32(v) }
        for v in [phase, momentum, 1, flags] { m += Apple.be32(v) }
        m += Apple.be16(px); m += Apple.be16(py)
        return m
    }
}
