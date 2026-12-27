import Foundation

/// base^e mod n, little-endian bytes. Public-key side only, and only for the licence exchange (inside TLS, no user secret in it).
func modPow(_ base: [UInt8], _ e: UInt32, _ n: [UInt8]) -> [UInt8] { modPow(base, exponent: (0..<4).map { UInt8(e >> (8 * UInt32($0)) & 255) }, n) }
/// The same for an exponent of any length. Slow and not constant time: a Mac's logins use SheepSSH's `MontgomeryContext`.
func modPow(_ base: [UInt8], exponent e: [UInt8], _ n: [UInt8]) -> [UInt8] {
    let c = (n.count + 3) / 4
    func limbs(_ b: [UInt8]) -> [UInt32] { (0..<c).map { i in (0..<4).reduce(0) { let k = i * 4 + $1; return $0 | (k < b.count ? UInt32(b[k]) << (8 * UInt32($1)) : 0) } } }
    let m = limbs(n)
    func reduceOnce(_ a: inout [UInt32], _ top: UInt32) {
        if top == 0 { for i in stride(from: c - 1, through: 0, by: -1) where a[i] != m[i] { if a[i] < m[i] { return }; break } }
        var borrow: Int64 = 0; for i in 0..<c { let d = Int64(a[i]) - Int64(m[i]) + borrow; a[i] = UInt32(truncatingIfNeeded: d); borrow = d >> 32 }
    }
    func mul(_ a: [UInt32], _ b: [UInt32]) -> [UInt32] {              // double and add
        var r = [UInt32](repeating: 0, count: c)
        for i in stride(from: c - 1, through: 0, by: -1) { for bit in stride(from: 31, through: 0, by: -1) {
            var top = r[c - 1] >> 31; for j in stride(from: c - 1, to: 0, by: -1) { r[j] = r[j] << 1 | r[j - 1] >> 31 }; r[0] <<= 1; reduceOnce(&r, top)
            if b[i] >> UInt32(bit) & 1 == 1 { var k: UInt64 = 0; for j in 0..<c { k += UInt64(r[j]) + UInt64(a[j]); r[j] = UInt32(truncatingIfNeeded: k); k >>= 32 }; top = UInt32(k); reduceOnce(&r, top) }
        } }
        return r
    }
    guard m.contains(where: { $0 != 0 }) else { return [UInt8](repeating: 0, count: n.count) }
    let b = limbs(base); var one = [UInt32](repeating: 0, count: c); one[0] = 1; var r = one, started = false
    for bit in stride(from: e.count * 8 - 1, through: 0, by: -1) {
        if started { r = mul(r, r) }
        if e[bit / 8] >> UInt8(bit % 8) & 1 == 1 { r = started ? mul(r, b) : b; started = true }
    }
    return Array(r.flatMap { v in (0..<4).map { UInt8(v >> (8 * UInt32($0)) & 255) } }.prefix(n.count))
}

/// The licence exchange (MS-RDPELE), as a client that holds no stored licence.
final class License {
    private var macKey: [UInt8] = [], key: [UInt8] = []
    let clientRandom: [UInt8], premaster: [UInt8], machine: String, user: String
    private static let platform = 0x0401_0000
    init(user: String, machine: String, clientRandom: [UInt8] = random(32), premaster: [UInt8] = random(48)) { self.user = user; self.machine = machine; self.clientRandom = clientRandom; self.premaster = premaster }

    static func keys(premaster p: [UInt8], client c: [UInt8], server s: [UInt8]) -> (mac: [UInt8], key: [UInt8]) {
        func h(_ k: [UInt8], _ i: String, _ a: [UInt8], _ b: [UInt8]) -> [UInt8] { md5(k + sha1(Array(i.utf8) + k + a + b)) }
        let master = ["A", "BB", "CCC"].flatMap { h(p, $0, c, s) }, blob = ["A", "BB", "CCC"].flatMap { h(master, $0, s, c) }
        return (Array(blob[..<16]), md5(Array(blob[16..<32]) + c + s))
    }
    static func mac(_ k: [UInt8], _ d: [UInt8]) -> [UInt8] {
        var n = Out(); n.le32(d.count)
        return md5(k + [UInt8](repeating: 0x5C, count: 48) + sha1(k + [UInt8](repeating: 0x36, count: 40) + n.b + d))
    }
    static func blob(_ t: Int, _ b: [UInt8]) -> [UInt8] { var o = Out(); o.le16(t); o.le16(b.count); return o.b + b }
    static func message(_ t: Int, _ b: [UInt8]) -> [UInt8] { var o = Out(); o.le16(0x80); o.le16(0); o.u8(t); o.u8(0x83); o.le16(b.count + 4); return o.b + b }

    /// The server's RSA key: (exponent, modulus little-endian).
    static func publicKey(_ cert: [UInt8]) throws -> (UInt32, [UInt8]) {
        var r = In(cert); let v = try r.le32() & 0x7FFF_FFFF
        if v == 1 {
            try r.skip(8); guard try r.le16() == 6 else { throw RDPError("licence: key type") }
            var k = try r.sub(try r.le16()); guard try k.le32() == 0x3141_5352 else { throw RDPError("licence: key") }
            let n = try k.le32() - 8; try k.skip(8); let e = try k.le32()
            guard (64...512).contains(n), e > 1 else { throw RDPError("licence: key size") }
            return (UInt32(e), try k.take(n))
        }
        guard v == 2 else { throw RDPError("licence: certificate version") }
        var last: [UInt8] = []; let n = try r.le32(); guard (1...200).contains(n) else { throw RDPError("licence: certificate chain") }
        for _ in 0..<n { last = try r.take(try r.le32()) }
        let (mb, eb) = try rsaKey(certificate: last); var m = In(mb), e = In(eb)
        var ev = 0; while e.left > 0 { ev = ev << 8 | (try e.u8()); guard ev < 1 << 32 else { throw RDPError("licence: exponent") } }
        let mod = Array(try m.take(m.left).drop { $0 == 0 }.reversed()); guard (64...512).contains(mod.count), ev > 1 else { throw RDPError("licence: key size") }
        return (UInt32(ev), mod)
    }

    /// nil = nothing to send; `done` = the server is satisfied.
    func receive(_ type: Int, _ d: inout In) throws -> (send: [UInt8]?, done: Bool) {
        switch type {
        case 0x01:
            let sr = try d.take(32); try d.skip(4); try d.skip(try d.le32()); try d.skip(try d.le32())
            _ = try d.le16(); try d.skip(try d.le16()); _ = try d.le16()
            let (e, n) = try License.publicKey(try d.take(try d.le16()))
            (macKey, key) = License.keys(premaster: premaster, client: clientRandom, server: sr)
            var o = Out(); o.le32(1); o.le32(License.platform); o.raw(clientRandom)
            o.raw(License.blob(2, modPow(premaster, e, n) + [UInt8](repeating: 0, count: 8)))
            o.raw(License.blob(15, Array(user.utf8) + [0])); o.raw(License.blob(16, Array(machine.utf8) + [0]))
            return (License.message(0x13, o.b), false)
        case 0x02:
            guard !key.isEmpty else { throw RDPError("licence: challenge out of order") }
            try d.skip(4); _ = try d.le16(); let c = RC4(key).run(try d.take(try d.le16()))
            guard License.mac(macKey, c) == (try d.take(16)) else { throw RDPError("licence: bad checksum") }
            var a = Out(); a.le16(0x0100); a.le16(0xFF00); a.le16(3); a.le16(c.count); a.raw(c)
            var h = Out(); h.le32(License.platform); h.raw(md5(Array(machine.utf8)))
            return (License.message(0x15, License.blob(9, RC4(key).run(a.b)) + License.blob(9, RC4(key).run(h.b)) + License.mac(macKey, a.b + h.b)), false)
        case 0x03, 0x04: return (nil, true)
        case 0xFF:
            let e = try d.le32(); if e == 7 { return (nil, true) }
            throw RDPError("the server refused a licence (\(e))")
        default: throw RDPError("licence message \(type)")
        }
    }
}
