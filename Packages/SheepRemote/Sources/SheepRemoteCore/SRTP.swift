import Foundation
#if canImport(CommonCrypto)
import CommonCrypto
#else
import Crypto
#endif

// SRTP and SRTCP (RFC 3711) with AES-256 in counter mode (RFC 6188) and HMAC-SHA1 cut to 80 bits: how a Mac protects the
// packets of its High Performance mode. Packets are opened where they lie and nothing is allocated for one, because twenty
// thousand of them may come in a second. On Apple's systems the ciphers are CommonCrypto's; elsewhere AES is ours below.

/// The six keys made from one 46-byte block (32 bytes of key, 14 of salt).
struct SRTPKeys {
    let rtp: [UInt8], rtpTag: [UInt8], rtpSalt: [UInt8], rtcp: [UInt8], rtcpTag: [UInt8], rtcpSalt: [UInt8]
    init(key: [UInt8], salt: [UInt8]) {
        func part(_ label: UInt8, _ n: Int) -> [UInt8] { Self.derive(key: key, salt: salt, label: label, count: n) }
        rtp = part(0, key.count); rtpTag = part(1, 20); rtpSalt = part(2, 14); rtcp = part(3, key.count); rtcpTag = part(4, 20); rtcpSalt = part(5, 14)
    }
    /// RFC 3711 4.3.3 at rate 0: the key stream under the master key, starting at the salt with the label in byte 7.
    static func derive(key: [UInt8], salt: [UInt8], label: UInt8, count: Int) -> [UInt8] {
        var o = [UInt8](repeating: 0, count: count); let c = CounterCipher(key)
        o.withUnsafeMutableBytes { _ = c.run(salt: salt, ssrc: 0, index: UInt64(label) << 48, $0) }
        return o
    }
}

/// AES in counter mode, one key, a new start for every packet.
final class CounterCipher {
    #if canImport(CommonCrypto)
    private var c: CCCryptorRef?
    private let key: [UInt8]
    init(_ key: [UInt8]) { precondition([16, 24, 32].contains(key.count)); self.key = key }
    deinit { if let c { CCCryptorRelease(c) } }
    private func start(_ iv: UnsafeRawPointer) -> Bool {
        // The header is of two minds whether counter mode can be reset, so the answer is looked at.
        if let c { if CCCryptorReset(c, iv) == kCCSuccess { return true }; CCCryptorRelease(c); self.c = nil }
        return CCCryptorCreateWithMode(CCOperation(kCCEncrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES), CCPadding(ccNoPadding), iv, key, key.count, nil, 0, 0, CCModeOptions(kCCModeOptionCTR_BE), &c) == kCCSuccess
    }
    private func stream(_ iv: UnsafeRawPointer, _ p: UnsafeMutableRawBufferPointer) -> Bool {
        guard p.count > 0 else { return true }; var n = 0
        return start(iv) && CCCryptorUpdate(c, p.baseAddress, p.count, p.baseAddress, p.count, &n) == kCCSuccess && n == p.count
    }
    #else
    private let aes: SoftAES
    init(_ key: [UInt8]) { aes = SoftAES(key) }
    private func stream(_ iv: UnsafeRawPointer, _ p: UnsafeMutableRawBufferPointer) -> Bool { aes.counter(iv, p); return true }
    #endif
    /// The packet's place is worked into the salt (RFC 3711 4.1.1): source in bytes 4-7, the 48-bit index in 8-13, 0 blocks so far.
    /// (In key derivation the label sits just above the index.) At most 65,536 blocks, far more than a datagram has.
    func run(salt: [UInt8], ssrc: UInt32, index: UInt64, _ p: UnsafeMutableRawBufferPointer) -> Bool {
        var iv: (UInt64, UInt64) = (0, 0)
        return withUnsafeMutableBytes(of: &iv) { iv in
            for i in 0..<14 { iv[i] = salt[i] }
            for i in 0..<4 { iv[4 + i] ^= UInt8(truncatingIfNeeded: ssrc >> UInt32(24 - 8 * i)) }
            for i in 0..<7 { iv[7 + i] ^= UInt8(truncatingIfNeeded: index >> UInt64(48 - 8 * i)) }
            return stream(iv.baseAddress!, p)
        }
    }
}

/// HMAC-SHA1 with the key worked in once; every packet starts from a copy of that state.
struct PacketTag {
    typealias Short = (UInt64, UInt16)                                   // the first ten bytes
    #if canImport(CommonCrypto)
    private var c = CCHmacContext()
    init(_ key: [UInt8]) { CCHmacInit(&c, CCHmacAlgorithm(kCCHmacAlgSHA1), key, key.count) }
    mutating func add(_ p: UnsafeRawBufferPointer) { CCHmacUpdate(&c, p.baseAddress, p.count) }
    private mutating func end() -> (UInt64, UInt64, UInt32) { var d: (UInt64, UInt64, UInt64) = (0, 0, 0); CCHmacFinal(&c, &d); return (d.0, d.1, UInt32(truncatingIfNeeded: d.2)) }
    #else
    private var c: HMAC<Insecure.SHA1>
    init(_ key: [UInt8]) { c = HMAC(key: SymmetricKey(data: key)) }
    mutating func add(_ p: UnsafeRawBufferPointer) { c.update(data: p) }
    private func end() -> (UInt64, UInt64, UInt32) { var d: (UInt64, UInt64, UInt64) = (0, 0, 0); withUnsafeMutableBytes(of: &d) { d in for (i, v) in c.finalize().enumerated() { d[i] = v } }; return (d.0, d.1, 0) }
    #endif
    /// The tag of what was added so far, and of the roll-over count behind it when there is one. The state itself stays.
    func short(_ roc: UInt32? = nil) -> Short {
        var t = self
        if var r = roc?.bigEndian { withUnsafeBytes(of: &r) { t.add($0) } }
        let d = t.end(); return (d.0, withUnsafeBytes(of: d.1) { $0.loadUnaligned(as: UInt16.self) })
    }
    /// All ten bytes are looked at whatever the first ones are.
    static func same(_ a: Short, _ p: UnsafeRawPointer) -> Bool {
        (a.0 ^ p.loadUnaligned(as: UInt64.self)) | UInt64(a.1 ^ p.loadUnaligned(fromByteOffset: 8, as: UInt16.self)) == 0
    }
    static func put(_ a: Short, _ p: UnsafeMutableRawPointer) { p.storeBytes(of: a.0, as: UInt64.self); p.storeBytes(of: a.1, toByteOffset: 8, as: UInt16.self) }
}

/// One direction of one flow. Not for two threads at once.
public final class SRTP {
    public static let keySize = 46, tag = 10
    /// How far behind the newest packet of its source one may be.
    static let window: UInt64 = 1024
    /// Sources in one set of keys. None is forgotten: a repeat of a forgotten one would be taken for new.
    static let most = 16

    /// What has come from one source: the newest place and one bit for each of the last 1,024.
    private struct Seen {
        let ssrc: UInt32; var top: UInt64, bits = [UInt64](repeating: 0, count: 16), refused = 0
        init(_ s: UInt32, _ first: UInt64) { ssrc = s; top = first; mark(first) }
        private mutating func mark(_ i: UInt64) { bits[Int(i >> 6 & 15)] |= 1 << (i & 63) }
        func open(_ i: UInt64) -> Bool { i > top || (top - i < SRTP.window && bits[Int(i >> 6 & 15)] >> (i & 63) & 1 == 0) }
        mutating func take(_ i: UInt64) {
            if i > top {
                if i - top >= SRTP.window { for k in 0..<16 { bits[k] = 0 } } else { var k = top + 1; while k <= i { bits[Int(k >> 6 & 15)] &= ~(1 << (k & 63)); k += 1 } }
                top = i
            }
            mark(i); refused = 0
        }
    }
    private var rtp: [Seen] = [], rtcp: [Seen] = []
    private let keys: SRTPKeys, cipher: CounterCipher, reportCipher: CounterCipher, tag: PacketTag, reportTag: PacketTag
    /// The number the next report of ours gets. It goes on when new keys come, so hand it to the next `SRTP` of the flow.
    public private(set) var reports: UInt32
    public private(set) var opened = 0, dropped = 0

    /// `block`: 32 bytes of key and 14 of salt, as they stand in the offer.
    public init(_ block: [UInt8], reports: UInt32 = 0) throws {
        guard block.count == Self.keySize else { throw RemoteError("media key size") }
        keys = SRTPKeys(key: Array(block[..<32]), salt: Array(block[32...])); self.reports = reports
        cipher = CounterCipher(keys.rtp); reportCipher = CounterCipher(keys.rtcp); tag = PacketTag(keys.rtpTag); reportTag = PacketTag(keys.rtcpTag)
    }

    /// Checks and opens an RTP packet where it lies. The place is the 48-bit packet number (roll-over count and sequence
    /// number); `count` is without the tag. nil = drop it.
    public func open(_ p: UnsafeMutableRawBufferPointer) -> (count: Int, place: UInt64)? {
        guard let head = RTPHeader.size(UnsafeRawBufferPointer(p)), p.count >= head + Self.tag, let base = p.baseAddress else { dropped += 1; return nil }
        let n = p.count - Self.tag, seq = UInt64(p[2]) << 8 | UInt64(p[3]), ssrc = p.loadUnaligned(fromByteOffset: 8, as: UInt32.self).bigEndian
        let at = rtp.firstIndex { $0.ssrc == ssrc }
        guard at != nil || rtp.count < Self.most else { dropped += 1; return nil }
        var state: PacketTag?
        func passes(_ place: UInt64) -> Bool {
            guard place >> 48 == 0 else { return false }
            if state == nil { state = tag; state!.add(UnsafeRawBufferPointer(start: base, count: n)) }
            return PacketTag.same(state!.short(UInt32(place >> 16)), base + n)
        }
        // The count nearest to the newest place; a sender begins with 0. When that one is out of reach or does not fit, the next
        // round: the beginning may have been lost on the way, just before the numbers began anew.
        var found: UInt64?, near = seq
        if let at {
            let top = rtp[at].top, round = top >> 16, low = top & 0xFFFF
            if seq + 0x8000 < low { near = (round + 1) << 16 | seq } else if seq > low + 0x8000, round > 0 { near = (round - 1) << 16 | seq } else { near = round << 16 | seq }
            let fresh = rtp[at].open(near); if near <= top, top - near < Self.window, !fresh { dropped += 1; return nil }   // a repeat
            if fresh, passes(near) { found = near } else if passes(near + 0x10000) { found = near + 0x10000 }
            else {
                // Several in a row that fit nowhere: the network, or this program, may have been away for many rounds. The tag decides.
                rtp[at].refused += 1
                if rtp[at].refused == 4 || rtp[at].refused % 68 == 0 { for k in 2..<UInt64(65) where passes(near + k << 16) { found = near + k << 16; break } }
            }
        } else if passes(near) { found = near } else if passes(near + 0x10000) { found = near + 0x10000 }
        guard let place = found, cipher.run(salt: keys.rtpSalt, ssrc: ssrc, index: place, UnsafeMutableRawBufferPointer(start: base + head, count: n - head)) else { dropped += 1; return nil }
        if let at { rtp[at].take(place) } else { rtp.append(Seen(ssrc, place)) }
        opened += 1; return (n, place)
    }

    /// Checks and opens a report where it lies; returns its size without number and tag.
    public func openReport(_ p: UnsafeMutableRawBufferPointer) -> Int? {
        guard p.count >= 8 + 4 + Self.tag, p[0] >> 6 == 2, let base = p.baseAddress else { dropped += 1; return nil }
        let n = p.count - Self.tag, word = p.loadUnaligned(fromByteOffset: n - 4, as: UInt32.self).bigEndian, place = UInt64(word & 0x7FFF_FFFF)
        let ssrc = p.loadUnaligned(fromByteOffset: 4, as: UInt32.self).bigEndian, at = rtcp.firstIndex { $0.ssrc == ssrc }
        if let at { guard rtcp[at].open(place) else { dropped += 1; return nil } } else if rtcp.count >= Self.most { dropped += 1; return nil }
        var t = reportTag; t.add(UnsafeRawBufferPointer(start: base, count: n))
        guard PacketTag.same(t.short(), base + n) else { dropped += 1; return nil }
        if word >> 31 == 1 { guard reportCipher.run(salt: keys.rtcpSalt, ssrc: ssrc, index: place, UnsafeMutableRawBufferPointer(start: base + 8, count: n - 12)) else { return nil } }
        if let at { rtcp[at].take(place) } else { rtcp.append(Seen(ssrc, place)) }
        opened += 1; return n - 4
    }

    /// Protects a compound report of ours, always encrypted. nil once the numbers are used up: never one key stream twice.
    public func sealReport(_ b: [UInt8]) -> [UInt8]? {
        guard b.count >= 8, reports < 0x8000_0000 else { return nil }
        let number = reports, n = b.count; reports += 1
        var o = Out(b); o.be16(Int((number | 0x8000_0000) >> 16)); o.be16(Int(number & 0xFFFF)); o.zero(Self.tag)
        let ok = o.b.withUnsafeMutableBytes { p in
            let base = p.baseAddress!, ssrc = p.loadUnaligned(fromByteOffset: 4, as: UInt32.self).bigEndian
            guard reportCipher.run(salt: keys.rtcpSalt, ssrc: ssrc, index: UInt64(number), UnsafeMutableRawBufferPointer(start: base + 8, count: n - 8)) else { return false }
            var t = reportTag; t.add(UnsafeRawBufferPointer(start: base, count: n + 4)); PacketTag.put(t.short(), base + n + 4); return true
        }
        return ok ? o.b : nil
    }

    /// Protects an RTP packet: the sender's half, for sound sent one day and for the tests' own Mac. The caller counts the rounds and
    /// must never use a place twice.
    func seal(_ b: [UInt8], round: UInt32) -> [UInt8]? {
        guard let head = b.withUnsafeBytes({ RTPHeader.size($0) }) else { return nil }
        var o = b; o += repeatElement(0, count: Self.tag); let n = b.count
        let ok = o.withUnsafeMutableBytes { p in
            let base = p.baseAddress!, ssrc = p.loadUnaligned(fromByteOffset: 8, as: UInt32.self).bigEndian, place = UInt64(round) << 16 | UInt64(p[2]) << 8 | UInt64(p[3])
            guard cipher.run(salt: keys.rtpSalt, ssrc: ssrc, index: place, UnsafeMutableRawBufferPointer(start: base + head, count: n - head)) else { return false }
            var t = tag; t.add(UnsafeRawBufferPointer(start: base, count: n)); PacketTag.put(t.short(round), base + n); return true
        }
        return ok ? o : nil
    }
}

/// AES (FIPS 197), encryption only, for systems without CommonCrypto. Table lookups are not constant time; the keys live for one
/// session and the packets' timing is all an outsider sees. Compiled everywhere so that the Mac's tests can check it.
final class SoftAES {
    private static let box: [UInt8] = {
        var s = [UInt8](repeating: 0x63, count: 256), p: UInt8 = 1, q: UInt8 = 1
        repeat {                                                   // p runs over the field by 3, q by its inverse
            p ^= p << 1 ^ (p & 0x80 != 0 ? 0x1B : 0); q ^= q << 1; q ^= q << 2; q ^= q << 4; if q & 0x80 != 0 { q ^= 0x09 }
            func turn(_ n: UInt8) -> UInt8 { q << n | q >> (8 - n) }
            s[Int(p)] = q ^ turn(1) ^ turn(2) ^ turn(3) ^ turn(4) ^ 0x63
        } while p != 1
        return s
    }()
    /// SubBytes and MixColumns in one lookup; the other three columns are this one turned.
    private static let table: [UInt32] = box.map { s in let v = UInt32(s), d = UInt32(s << 1 ^ (s & 0x80 != 0 ? 0x1B : 0)); return d << 24 | v << 16 | v << 8 | (d ^ v) }
    private let w: [UInt32], rounds: Int
    init(_ key: [UInt8]) {
        let k = key.count / 4, s = Self.box; precondition([4, 6, 8].contains(k) && key.count % 4 == 0); rounds = k + 6
        func sub(_ v: UInt32) -> UInt32 { UInt32(s[Int(v >> 24)]) << 24 | UInt32(s[Int(v >> 16 & 255)]) << 16 | UInt32(s[Int(v >> 8 & 255)]) << 8 | UInt32(s[Int(v & 255)]) }
        var w = (0..<k).map { i in (0..<4).reduce(UInt32(0)) { $0 << 8 | UInt32(key[i * 4 + $1]) } }, rc: UInt32 = 1
        for i in k..<4 * (k + 7) {
            var t = w[i - 1]
            if i % k == 0 { t = sub(t << 8 | t >> 24) ^ rc << 24; rc = rc << 1 ^ (rc & 0x80 != 0 ? 0x11B : 0) } else if k > 6, i % k == 4 { t = sub(t) }
            w.append(w[i - k] ^ t)
        }
        self.w = w
    }
    private func block(_ x: (UInt32, UInt32, UInt32, UInt32)) -> (UInt32, UInt32, UInt32, UInt32) {
        w.withUnsafeBufferPointer { w in Self.table.withUnsafeBufferPointer { t in Self.box.withUnsafeBufferPointer { s in
            var (a, b, c, d) = (x.0 ^ w[0], x.1 ^ w[1], x.2 ^ w[2], x.3 ^ w[3])
            @inline(__always) func mix(_ a: UInt32, _ b: UInt32, _ c: UInt32, _ d: UInt32) -> UInt32 {
                let q = t[Int(b >> 16 & 255)], r = t[Int(c >> 8 & 255)], e = t[Int(d & 255)]
                return t[Int(a >> 24)] ^ (q >> 8 | q << 24) ^ (r >> 16 | r << 16) ^ (e >> 24 | e << 8)
            }
            @inline(__always) func last(_ a: UInt32, _ b: UInt32, _ c: UInt32, _ d: UInt32) -> UInt32 { UInt32(s[Int(a >> 24)]) << 24 | UInt32(s[Int(b >> 16 & 255)]) << 16 | UInt32(s[Int(c >> 8 & 255)]) << 8 | UInt32(s[Int(d & 255)]) }
            var k = 4
            for _ in 1..<rounds { (a, b, c, d) = (mix(a, b, c, d) ^ w[k], mix(b, c, d, a) ^ w[k + 1], mix(c, d, a, b) ^ w[k + 2], mix(d, a, b, c) ^ w[k + 3]); k += 4 }
            return (last(a, b, c, d) ^ w[k], last(b, c, d, a) ^ w[k + 1], last(c, d, a, b) ^ w[k + 2], last(d, a, b, c) ^ w[k + 3])
        } } }
    }
    /// Counter mode; only the last 32 bits count, which SRTP never fills.
    func counter(_ iv: UnsafeRawPointer, _ p: UnsafeMutableRawBufferPointer) {
        func word(_ i: Int) -> UInt32 { iv.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self).bigEndian }
        var x = (word(0), word(1), word(2), word(3)), at = 0
        while at < p.count {
            let k = block(x); x.3 &+= 1; var key = (k.0.bigEndian, k.1.bigEndian, k.2.bigEndian, k.3.bigEndian); let n = min(16, p.count - at)
            withUnsafeBytes(of: &key) { key in for i in 0..<n { p[at + i] ^= key[i] } }
            at += n
        }
    }
}
