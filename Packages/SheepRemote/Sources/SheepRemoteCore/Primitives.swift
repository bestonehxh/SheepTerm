import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// The old algorithms RDP and VNC still ask for. MD5, SHA and HMAC are the platform's (CryptoKit / swift-crypto); MD4, RC4,
// DES and AES-ECB, which those do not have, are written here from RFC 1320, FIPS 46-3 and FIPS 197 and pinned by the
// published vectors and by CommonCrypto (tests). None protects a session: TLS does that. Table lookups are not constant
// time; every key here is made for one login on this Mac's own CPU.

func md5(_ b: [UInt8]) -> [UInt8] { Array(Insecure.MD5.hash(data: b)) }
func sha1(_ b: [UInt8]) -> [UInt8] { Array(Insecure.SHA1.hash(data: b)) }
func sha256(_ b: [UInt8]) -> [UInt8] { Array(SHA256.hash(data: b)) }
func hmacMD5(_ k: [UInt8], _ b: [UInt8]) -> [UInt8] { Array(HMAC<Insecure.MD5>.authenticationCode(for: b, using: SymmetricKey(data: k))) }
/// Cryptographic on every platform Swift runs on (arc4random_buf, getrandom, BCryptGenRandom).
func random(_ n: Int) -> [UInt8] { var g = SystemRandomNumberGenerator(); return (0..<n).map { _ in g.next() } }

func md4(_ m: [UInt8]) -> [UInt8] {
    var h: [UInt32] = [0x6745_2301, 0xEFCD_AB89, 0x98BA_DCFE, 0x1032_5476]
    var p = m + [0x80]; p += [UInt8](repeating: 0, count: (120 - p.count % 64) % 64)
    let bits = UInt64(m.count) * 8; p += (0..<8).map { UInt8(truncatingIfNeeded: bits >> (8 * UInt64($0))) }
    let order: [[Int]] = [Array(0..<16), [0, 4, 8, 12, 1, 5, 9, 13, 2, 6, 10, 14, 3, 7, 11, 15], [0, 8, 4, 12, 2, 10, 6, 14, 1, 9, 5, 13, 3, 11, 7, 15]]
    let turns: [[UInt32]] = [[3, 7, 11, 19], [3, 5, 9, 13], [3, 9, 11, 15]], add: [UInt32] = [0, 0x5A82_7999, 0x6ED9_EBA1]
    for at in stride(from: 0, to: p.count, by: 64) {
        let x: [UInt32] = (0..<16).map { (i: Int) -> UInt32 in
            var v: UInt32 = 0
            for k in 0..<4 { v |= UInt32(p[at + i * 4 + k]) << UInt32(8 * k) }
            return v
        }
        var (a, b, c, d) = (h[0], h[1], h[2], h[3])
        for r in 0..<3 { for i in 0..<16 {
            let f: UInt32
            switch r { case 0: f = (b & c) | (~b & d); case 1: f = (b & c) | (b & d) | (c & d); default: f = b ^ c ^ d }
            let t = a &+ f &+ x[order[r][i]] &+ add[r], s = turns[r][i % 4]
            (a, b, c, d) = (d, t << s | t >> (32 - s), b, c)
        } }
        h[0] &+= a; h[1] &+= b; h[2] &+= c; h[3] &+= d
    }
    return h.flatMap { v in (0..<4).map { UInt8(truncatingIfNeeded: v >> (8 * UInt32($0))) } }
}

final class RC4 {
    private var s = (0..<256).map { UInt8($0) }, i = 0, j = 0
    init(_ k: [UInt8]) { var j = 0; for i in 0..<256 { j = (j + Int(s[i]) + Int(k[i % k.count])) & 255; s.swapAt(i, j) } }
    func run(_ b: [UInt8]) -> [UInt8] {
        b.map { i = (i + 1) & 255; j = (j + Int(s[i])) & 255; s.swapAt(i, j); return $0 ^ s[(Int(s[i]) + Int(s[j])) & 255] }
    }
}

/// DES in ECB, encryption only, whole blocks.
enum DES {
    private static let ip: [UInt8] = [58, 50, 42, 34, 26, 18, 10, 2, 60, 52, 44, 36, 28, 20, 12, 4, 62, 54, 46, 38, 30, 22, 14, 6, 64, 56, 48, 40, 32, 24, 16, 8, 57, 49, 41, 33, 25, 17, 9, 1, 59, 51, 43, 35, 27, 19, 11, 3, 61, 53, 45, 37, 29, 21, 13, 5, 63, 55, 47, 39, 31, 23, 15, 7]
    private static let fp: [UInt8] = { var o = [UInt8](repeating: 0, count: 64); for (i, v) in ip.enumerated() { o[Int(v) - 1] = UInt8(i + 1) }; return o }()
    private static let p: [UInt8] = [16, 7, 20, 21, 29, 12, 28, 17, 1, 15, 23, 26, 5, 18, 31, 10, 2, 8, 24, 14, 32, 27, 3, 9, 19, 13, 30, 6, 22, 11, 4, 25]
    private static let pc1: [UInt8] = [57, 49, 41, 33, 25, 17, 9, 1, 58, 50, 42, 34, 26, 18, 10, 2, 59, 51, 43, 35, 27, 19, 11, 3, 60, 52, 44, 36, 63, 55, 47, 39, 31, 23, 15, 7, 62, 54, 46, 38, 30, 22, 14, 6, 61, 53, 45, 37, 29, 21, 13, 5, 28, 20, 12, 4]
    private static let pc2: [UInt8] = [14, 17, 11, 24, 1, 5, 3, 28, 15, 6, 21, 10, 23, 19, 12, 4, 26, 8, 16, 7, 27, 20, 13, 2, 41, 52, 31, 37, 47, 55, 30, 40, 51, 45, 33, 48, 44, 49, 39, 56, 34, 53, 46, 42, 50, 36, 29, 32]
    private static let s: [[UInt8]] = [
        [14, 4, 13, 1, 2, 15, 11, 8, 3, 10, 6, 12, 5, 9, 0, 7, 0, 15, 7, 4, 14, 2, 13, 1, 10, 6, 12, 11, 9, 5, 3, 8, 4, 1, 14, 8, 13, 6, 2, 11, 15, 12, 9, 7, 3, 10, 5, 0, 15, 12, 8, 2, 4, 9, 1, 7, 5, 11, 3, 14, 10, 0, 6, 13],
        [15, 1, 8, 14, 6, 11, 3, 4, 9, 7, 2, 13, 12, 0, 5, 10, 3, 13, 4, 7, 15, 2, 8, 14, 12, 0, 1, 10, 6, 9, 11, 5, 0, 14, 7, 11, 10, 4, 13, 1, 5, 8, 12, 6, 9, 3, 2, 15, 13, 8, 10, 1, 3, 15, 4, 2, 11, 6, 7, 12, 0, 5, 14, 9],
        [10, 0, 9, 14, 6, 3, 15, 5, 1, 13, 12, 7, 11, 4, 2, 8, 13, 7, 0, 9, 3, 4, 6, 10, 2, 8, 5, 14, 12, 11, 15, 1, 13, 6, 4, 9, 8, 15, 3, 0, 11, 1, 2, 12, 5, 10, 14, 7, 1, 10, 13, 0, 6, 9, 8, 7, 4, 15, 14, 3, 11, 5, 2, 12],
        [7, 13, 14, 3, 0, 6, 9, 10, 1, 2, 8, 5, 11, 12, 4, 15, 13, 8, 11, 5, 6, 15, 0, 3, 4, 7, 2, 12, 1, 10, 14, 9, 10, 6, 9, 0, 12, 11, 7, 13, 15, 1, 3, 14, 5, 2, 8, 4, 3, 15, 0, 6, 10, 1, 13, 8, 9, 4, 5, 11, 12, 7, 2, 14],
        [2, 12, 4, 1, 7, 10, 11, 6, 8, 5, 3, 15, 13, 0, 14, 9, 14, 11, 2, 12, 4, 7, 13, 1, 5, 0, 15, 10, 3, 9, 8, 6, 4, 2, 1, 11, 10, 13, 7, 8, 15, 9, 12, 5, 6, 3, 0, 14, 11, 8, 12, 7, 1, 14, 2, 13, 6, 15, 0, 9, 10, 4, 5, 3],
        [12, 1, 10, 15, 9, 2, 6, 8, 0, 13, 3, 4, 14, 7, 5, 11, 10, 15, 4, 2, 7, 12, 9, 5, 6, 1, 13, 14, 0, 11, 3, 8, 9, 14, 15, 5, 2, 8, 12, 3, 7, 0, 4, 10, 1, 13, 11, 6, 4, 3, 2, 12, 9, 5, 15, 10, 11, 14, 1, 7, 6, 0, 8, 13],
        [4, 11, 2, 14, 15, 0, 8, 13, 3, 12, 9, 7, 5, 10, 6, 1, 13, 0, 11, 7, 4, 9, 1, 10, 14, 3, 5, 12, 2, 15, 8, 6, 1, 4, 11, 13, 12, 3, 7, 14, 10, 15, 6, 8, 0, 5, 9, 2, 6, 11, 13, 8, 1, 4, 10, 7, 9, 5, 0, 15, 14, 2, 3, 12],
        [13, 2, 8, 4, 6, 15, 11, 1, 10, 9, 3, 14, 5, 0, 12, 7, 1, 15, 13, 8, 10, 3, 7, 4, 12, 5, 6, 11, 0, 14, 9, 2, 7, 11, 4, 1, 9, 12, 14, 2, 0, 6, 10, 13, 15, 3, 5, 8, 2, 1, 14, 7, 4, 10, 8, 13, 15, 12, 9, 0, 3, 5, 6, 11]]
    /// Bits counted from the left of a `width`-bit number, as the standard numbers them.
    private static func pick(_ v: UInt64, _ width: UInt64, _ t: [UInt8]) -> UInt64 { t.reduce(0) { $0 << 1 | v >> (width - UInt64($1)) & 1 } }
    static func encrypt(key: [UInt8], _ d: [UInt8]) -> [UInt8] {
        precondition(key.count == 8 && d.count % 8 == 0)
        func word(_ b: ArraySlice<UInt8>) -> UInt64 { b.reduce(0) { $0 << 8 | UInt64($1) } }
        let k = pick(word(key[...]), 64, pc1); var c = k >> 28, e = k & 0xFFF_FFFF, sub: [UInt64] = []
        for i in 0..<16 {
            for _ in 0..<([0, 1, 8, 15].contains(i) ? 1 : 2) { c = (c << 1 | c >> 27) & 0xFFF_FFFF; e = (e << 1 | e >> 27) & 0xFFF_FFFF }
            sub.append(pick(c << 28 | e, 56, pc2))
        }
        var o: [UInt8] = []
        for at in stride(from: 0, to: d.count, by: 8) {
            let v = pick(word(d[at..<at + 8]), 64, ip); var l = v >> 32, r = v & 0xFFFF_FFFF
            for k in sub {
                var f: UInt64 = 0
                for box in 0..<8 {
                    // Six bits: the box's four and a neighbour on each side, wrapping round the 32.
                    let wide = r << 33 | r << 1 | r >> 31, six = Int((wide >> UInt64(28 - 4 * box) ^ k >> UInt64(42 - 6 * box)) & 63)
                    f = f << 4 | UInt64(s[box][(six >> 4 & 2 | six & 1) * 16 + (six >> 1 & 15)])
                }
                (l, r) = (r, l ^ pick(f, 32, p))
            }
            let end = pick(r << 32 | l, 64, fp); o += (0..<8).map { UInt8(truncatingIfNeeded: end >> (56 - 8 * UInt64($0))) }
        }
        return o
    }
}

/// AES-128 in ECB, encryption only, whole blocks: what Apple's VNC login wraps the name and password in.
enum AES128 {
    private static func twice(_ v: UInt8) -> UInt8 { v << 1 ^ (v & 0x80 != 0 ? 0x1B : 0) }
    private static let box: [UInt8] = {
        var s = [UInt8](repeating: 0x63, count: 256), p: UInt8 = 1, q: UInt8 = 1
        repeat {                                                   // p runs over the field by 3, q by its inverse
            p ^= twice(p); q ^= q << 1; q ^= q << 2; q ^= q << 4; if q & 0x80 != 0 { q ^= 0x09 }
            func turn(_ n: UInt8) -> UInt8 { q << n | q >> (8 - n) }
            s[Int(p)] = q ^ turn(1) ^ turn(2) ^ turn(3) ^ turn(4) ^ 0x63
        } while p != 1
        return s
    }()
    static func encrypt(key: [UInt8], _ d: [UInt8]) -> [UInt8] {
        precondition(key.count == 16 && d.count % 16 == 0)
        var w = key, rc: UInt8 = 1
        for i in stride(from: 16, to: 176, by: 4) {
            var t = Array(w[(i - 4)..<i]); if i % 16 == 0 { t = [box[Int(t[1])] ^ rc, box[Int(t[2])], box[Int(t[3])], box[Int(t[0])]]; rc = twice(rc) }
            for k in 0..<4 { w.append(w[i - 16 + k] ^ t[k]) }
        }
        var o: [UInt8] = []
        for at in stride(from: 0, to: d.count, by: 16) {
            var s = (0..<16).map { d[at + $0] ^ w[$0] }
            for r in 1...10 {
                s = (0..<16).map { box[Int(s[($0 + 4 * ($0 % 4)) % 16])] }
                if r < 10 { for c in stride(from: 0, to: 16, by: 4) {
                    let a = Array(s[c..<c + 4]), all = a[0] ^ a[1] ^ a[2] ^ a[3]
                    for k in 0..<4 { s[c + k] = a[k] ^ all ^ twice(a[k] ^ a[(k + 1) % 4]) }
                } }
                for k in 0..<16 { s[k] ^= w[r * 16 + k] }
            }
            o += s
        }
        return o
    }
}

/// The RSA key inside an X.509 certificate (RFC 5280), found by walking its DER: (modulus, exponent), big-endian.
func rsaKey(certificate: [UInt8]) throws -> (n: [UInt8], e: [UInt8]) {
    var top = In(certificate), cert = try top.der(0x30), tbs = try cert.der(0x30)
    if tbs.left > 0, tbs.b[tbs.at] == 0xA0 { _ = try tbs.der(0xA0) }       // version
    _ = try tbs.der(2); for _ in 0..<4 { _ = try tbs.der(0x30) }            // serial; algorithm, issuer, validity, subject
    var info = try tbs.der(0x30); _ = try info.der(0x30)            // licence servers name the algorithm in more than one way
    var bits = try info.der(3); try bits.skip(1)
    var key = try bits.der(0x30), n = try key.der(2), e = try key.der(2)
    return (try n.take(n.left), try e.take(e.left))
}
