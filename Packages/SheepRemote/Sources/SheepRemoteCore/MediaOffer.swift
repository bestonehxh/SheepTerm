import Foundation

// The offer of High Performance mode (client message 28) and what the Mac says to it (rectangles of encoding 1010). Each of the two
// proposals is a binary property list around a zlib stream around a protobuf message. The fields are the fewest a Mac was seen to
// take; nothing in them says who we are or on what. All keys are drawn here, both directions, fresh for every offer.

/// The protobuf wire form, writing only.
struct Proto {
    private(set) var b: [UInt8] = []
    private mutating func varint(_ v: UInt64) { var v = v; while v > 127 { b.append(UInt8(v & 127) | 128); v >>= 7 }; b.append(UInt8(v)) }
    mutating func number(_ field: UInt64, _ v: UInt64) { varint(field << 3); varint(v) }
    mutating func message(_ field: UInt64, _ m: Proto) { varint(field << 3 | 2); varint(UInt64(m.b.count)); b += m.b }
    init(_ numbers: (UInt64, UInt64)...) { for (f, v) in numbers { number(f, v) } }
}

/// A zlib stream of stored blocks (RFC 1950, 1951): larger than a packed one and just as valid. Assumed, not seen: that the Mac takes any
/// valid stream; the ones it was sent so far were packed.
func zlibStored(_ d: [UInt8]) -> [UInt8] {
    var o = Out([0x78, 0x01]), at = 0
    repeat { let n = min(d.count - at, 65535); o.u8(at + n == d.count ? 1 : 0); o.le16(n); o.le16(~n); o.b += d[at..<at + n]; at += n } while at < d.count
    var a: UInt32 = 1, b: UInt32 = 0; for v in d { a = (a + UInt32(v)) % 65521; b = (b + a) % 65521 }
    o.be16(Int(b)); o.be16(Int(a)); return o.b
}

/// Apple's binary property list, as much of it as one flat dictionary needs.
enum BinaryPlist {
    enum Value { case int(UInt8), text(String), data([UInt8]) }
    static func write(_ d: [(String, Value)]) -> [UInt8] {
        precondition(d.count < 15)                                       // also keeps every object number in one byte
        func sized(_ kind: Int, _ b: [UInt8]) -> [UInt8] {
            var o = Out(); if b.count < 15 { o.u8(kind << 4 | b.count) } else { o.u8(kind << 4 | 15); if b.count < 256 { o.u8(0x10); o.u8(b.count) } else { o.u8(0x11); o.be16(b.count) } }
            return o.b + b
        }
        func object(_ v: Value) -> [UInt8] { switch v { case .int(let n): [0x10, n]; case .text(let s): sized(5, Array(s.utf8)); case .data(let b): sized(4, b) } }   // text: ASCII only
        let n = d.count
        var head: [UInt8] = [UInt8(0xD0 | n)]; for i in 1...2 * n { head.append(UInt8(i)) }
        var objects: [[UInt8]] = [head]
        for (key, _) in d { objects.append(object(.text(key))) }
        for (_, value) in d { objects.append(object(value)) }
        var o = Out(Array("bplist00".utf8)), at: [Int] = []; for x in objects { at.append(o.b.count); o.raw(x) }
        let table = o.b.count; for a in at { o.be16(a) }
        o.zero(6); o.u8(2); o.u8(1); for v in [objects.count, 0, table] { o.zero(4); o.be16(v >> 16); o.be16(v) }
        return o.b
    }
}

/// One offer: the message to send inside a record, and the secrets it carries.
public struct MediaOffer: Sendable {
    /// Our identifiers for the two flows. One pair for a whole connection: an offer after a new size takes the pair of the one before.
    public struct Sources: Sendable, Equatable { public let sound: UInt32, picture: UInt32 }
    public let message: [UInt8]
    public let sources: Sources, strips: Int
    public let soundUp: [UInt8], soundDown: [UInt8], pictureUp: [UInt8], pictureDown: [UInt8]

    /// `strips`: 1 or 4. `fullColour`: 4:4:4, else 4:2:0. `limit`: bits a second the Mac keeps to. `draw` must be a generator fit for keys.
    public init(strips: Int = 1, fullColour: Bool = true, limit: Int = 60_000_000, sources: Sources? = nil) throws { try self.init(strips: strips, fullColour: fullColour, limit: limit, sources: sources, draw: random) }
    init(strips: Int, fullColour: Bool, limit: Int, sources: Sources?, draw: (Int) -> [UInt8]) throws {
        guard strips == 1 || strips == 4, limit > 0 else { throw RemoteError("media offer: strips or rate") }
        func bytes(_ n: Int) throws -> [UInt8] { let b = draw(n); guard b.count == n, n < 16 || b.contains(where: { $0 != b[0] }) else { throw RemoteError("no random numbers for the media keys") }; return b }
        /// Neither 0 nor the other one's.
        func source(not other: UInt32) throws -> UInt32 { for _ in 0..<8 { let v = try bytes(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }; if v != 0, v != other { return v } }; throw RemoteError("no random numbers for the media keys") }
        func call() throws -> String {
            var b = try bytes(16); b[6] = b[6] & 15 | 0x40; b[8] = b[8] & 63 | 0x80; let h = b.map { ($0 < 16 ? "0" : "") + String($0, radix: 16, uppercase: true) }.joined()
            var o = ""; for (i, c) in h.enumerated() { if [8, 12, 16, 20].contains(i) { o += "-" }; o.append(c) }; return o
        }
        let s: Sources
        if let sources { s = sources } else { let a = try source(not: 0); s = Sources(sound: a, picture: try source(not: a)) }
        let sound = Self.proposal(mode: 8, Self.sound(s.sound, limit), call: try call())
        let picture = Self.proposal(mode: 7, Self.picture(s.picture, strips: strips, fullColour: fullColour, limit), call: try call())
        let id = try bytes(16), k = try (0..<4).map { _ in try bytes(SRTP.keySize) }
        self.sources = s; self.strips = strips; soundUp = k[0]; soundDown = k[1]; pictureUp = k[2]; pictureDown = k[3]
        // Bit 0: sixty pictures a second. Bit 2: the pointer is not drawn into them, we draw it.
        message = Self.message(version: 3, options: 5, id: id, keys: k, sound: sound, picture: picture)
    }

    static func message(version: Int, options: UInt32, id: [UInt8], keys: [[UInt8]], sound: [UInt8], picture: [UInt8]) -> [UInt8] {
        var o = Out(); o.be16(version); o.be16(Int(options >> 16)); o.be16(Int(options & 0xFFFF)); o.be16(sound.count); o.be16(picture.count); o.zero(6); o.raw(id)
        o.raw(keys[0]); o.raw(keys[1]); o.raw(sound); o.raw(keys[2]); o.raw(keys[3]); o.raw(picture)
        var m = Out([0x1C, 0]); m.be16(o.b.count); return m.b + o.b
    }
    static func proposal(mode: UInt8, _ m: Proto, call: String) -> [UInt8] {
        BinaryPlist.write([("avcMediaStreamNegotiatorMode", .int(mode)), ("avcMediaStreamNegotiatorMediaBlob", .data(zlibStored(m.b))), ("avcMediaStreamOptionCallID", .text(call))])
    }
    /// The row with 262,144 caps the picture; the others are what Apple's viewer names, in case another Mac goes by one of them.
    private static func rates(_ m: inout Proto, _ limit: Int) {
        for (v, kind) in [(UInt64(limit), UInt64(262_144)), (20_000_000, 98_304), (40_000_000, 12_288), (6_000_000, 131_072), (100_000_000, 1_048_576), (75_000_000, 524_288)] { m.message(9, Proto((1, 0), (2, v), (3, kind))) }
    }
    static func sound(_ source: UInt32, _ limit: Int) -> Proto {
        var m = Proto((1, 1), (2, 1)); m.message(3, Proto((1, UInt64(source)), (2, 0), (3, 0), (4, 7807), (5, 0), (6, 0))); rates(&m, limit); return m
    }
    static func picture(_ source: UInt32, strips: Int, fullColour: Bool, _ limit: Int) -> Proto {
        var codec = Proto((1, 100)); for k in UInt64(1)...2 { codec.message(2, Proto((1, 1), (2, k), (3, 50_115), (4, 0))) }; codec.number(4, 14)
        var s = Proto((1, UInt64(source)), (2, 0)); s.message(3, codec); s.number(6, UInt64(strips)); s.number(7, 1); if fullColour { s.number(8, 255) }; s.number(9, 1); s.number(12, 1)
        var m = Proto((1, 1), (2, 1)); m.message(5, s); rates(&m, limit); return m
    }
}

/// The content of a rectangle of encoding 1010.
public enum MediaNotice: Equatable, Sendable {
    /// The Mac is ready for an offer; it will send from these UDP ports, and to the same numbers. `second`: the port of a second picture stream.
    case ready(sound: Int, picture: Int, second: Int?, flags: UInt32)
    /// The offer is taken. Sizes in bytes of the Mac's own proposals, which nobody needs to read.
    case accepted(sound: Int, picture: Int)
    case refused(MediaRefusal)

    /// The whole rectangle: its first two bytes say how many follow them.
    init(_ rectangle: [UInt8]) throws {
        var d = In(rectangle); guard try d.be16() == d.left else { throw RemoteError("media notice: length") }
        let a = try d.be16(), b = try d.be16()
        switch (a, b) {
        case (1, 1):
            // The short form has no ports.
            guard d.left >= 12 else { self = .refused(.inUse); return }
            try d.skip(4); let sound = try d.be16(); try d.skip(4); let picture = try d.be16()
            var flags: UInt32 = 0, second = 0
            if d.left >= 4 { flags = UInt32(try d.be16()) << 16 | UInt32(try d.be16()) }
            if d.left >= 2 { second = try d.be16() }
            guard sound >= 1024, picture >= 1024, sound != picture else { throw RemoteError("media notice: ports") }
            self = .ready(sound: sound, picture: picture, second: second >= 1024 ? second : nil, flags: flags)
        case (2, 2):
            try d.skip(4); let s = try d.be16(), p = try d.be16(); try d.skip(6)
            guard s > 0, p > 0, s <= 16384, p <= 16384, d.left == s + p else { throw RemoteError("media answer: sizes") }
            self = .accepted(sound: s, picture: p)
        default: self = .refused(.offer(a, b))
        }
    }
}

public enum MediaRefusal: Error, Equatable, Sendable, CustomStringConvertible {
    /// Another viewer has High Performance already.
    case inUse
    /// The Mac did not like the offer (3 and 1 were seen), or somebody else has the mode: it does not say which.
    case offer(Int, Int)
    public var description: String { switch self { case .inUse: "another viewer uses High Performance"; case .offer: "the Mac refused High Performance" } }
}
