import Foundation

/// Our own inflate (RFC 1950 / 1951) for a stream that lives as long as the connection.
/// Each `append` must end on a flushed block (what every VNC server does per rectangle); the last
/// 32 KB of output stay as the window for the next one.
public final class Inflate {
    /// A stream that stands alone. The bytes are the decoder's own memory: they are gone with it, so they are used in here.
    static func whole<T>(_ d: UnsafeBufferPointer<UInt8>, limit: Int, _ use: (UnsafeBufferPointer<UInt8>) throws -> T) throws -> T {
        let z = Inflate(); return try withExtendedLifetime(z) { try use(try z.append(d, limit: limit)) }
    }
    // What a symbol means, ready to use: literal = lit | byte << 16, end of block = eob, else base << 16 | extra bits << 8.
    // The low byte is the code's own length; 0 = no such short code.
    private static let lit: UInt32 = 1 << 31, eob: UInt32 = 1 << 15, bad: UInt32 = 1 << 14, wide = 11
    private static let lens: [UInt32] = {
        let base: [UInt32] = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258]
        let ext: [UInt32] = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]
        return (0..<256).map { lit | $0 << 16 } + [eob] + zip(base, ext).map { $0 << 16 | $1 << 8 } + [bad, bad]
    }()
    private static let dists: [UInt32] = (0..<30).map { i in let e = i < 4 ? 0 : (i >> 1) - 1; return UInt32((i < 4 ? i : (2 + i & 1) << e) + 1) << 16 | UInt32(e) << 8 } + [bad, bad]
    private static let plain: [UInt32] = (0..<19).map { UInt32($0) << 16 }

    private final class Table {
        let fast = UnsafeMutablePointer<UInt32>.allocate(capacity: 1 << wide), sym = UnsafeMutablePointer<UInt32>.allocate(capacity: 320), count = UnsafeMutablePointer<Int>.allocate(capacity: 16), next = UnsafeMutablePointer<Int>.allocate(capacity: 32)
        deinit { next.deallocate(); fast.deallocate(); sym.deallocate(); count.deallocate() }
        func build(_ lens: ArraySlice<UInt8>, _ meaning: [UInt32]) throws {
            count.update(repeating: 0, count: 16)
            for l in lens { count[Int(l)] += 1 }; count[0] = 0
            var left = 1; for l in 1...15 { left = left << 1 - count[l]; if left < 0 { throw RFBError("inflate: code lengths") } }
            if left > 0 { fast.update(repeating: 0, count: 1 << wide) }
            let off = next, code = next + 16; var c = 0; off[1] = 0
            for l in 1...15 { if l < 15 { off[l + 1] = off[l] + count[l] }; code[l] = c; c = (c + count[l]) << 1 }
            for (s, l8) in lens.enumerated() where l8 > 0 {
                let l = Int(l8), e = meaning[s] | UInt32(l); sym[off[l]] = e; off[l] += 1
                if l <= wide { var k = Int((UInt32(code[l]).bitReversed) >> UInt32(32 - l)); while k < 1 << wide { fast[k] = e; k += 1 << l } }
                else { fast[Int(UInt32(code[l]).bitReversed >> UInt32(32 - l)) & (1 << wide - 1)] = 0 }
                code[l] += 1
            }
        }
    }
    private struct Bits {
        var p: UnsafePointer<UInt8>, end: UnsafePointer<UInt8>, bits: UInt64 = 0, nb = 0
        mutating func fill() { while nb <= 56, p < end { bits |= UInt64(p.pointee) << UInt64(nb); p += 1; nb += 8 } }
        mutating func take(_ k: Int) throws -> Int {
            if nb < k { fill(); if nb < k { throw RFBError("inflate: cut short") } }
            let v = Int(bits & (1 << UInt64(k) - 1)); bits >>= UInt64(k); nb -= k; return v
        }
        mutating func symbol(_ t: Table) throws -> UInt32 {
            if nb < 15 { fill() }
            var e = t.fast[Int(bits & UInt64(1 << wide - 1))]
            if e == 0 { e = try Inflate.long(bits, t) }
            let l = Int(e & 15); guard l <= nb else { throw RFBError("inflate: cut short") }
            bits >>= UInt64(l); nb -= l; return e
        }
    }
    /// A code longer than the fast table's index, bit by bit.
    private static func long(_ bits: UInt64, _ t: Table) throws -> UInt32 {
        var code = 0, first = 0, index = 0
        for l in 1...15 {
            code |= Int(bits >> UInt64(l - 1) & 1); let c = t.count[l]
            if code - c < first { return t.sym[index + code - first] }
            index += c; first = (first + c) << 1; code <<= 1
        }
        throw RFBError("inflate: bad code")
    }

    private var out: UnsafeMutablePointer<UInt8>, cap = 1 << 17, n = 0, started = false
    private var litT = Table(), distT = Table()
    private let ownL = Table(), ownD = Table(), lenT = Table(), fixL = Table(), fixD = Table(); private var haveFixed = false
    public init() { out = .allocate(capacity: cap) }
    deinit { out.deallocate() }
    private func grow(_ k: Int) {
        guard n + k + 16 > cap else { return }
        cap = max(cap * 2, n + k + 16); let q = UnsafeMutablePointer<UInt8>.allocate(capacity: cap); memcpy(q, out, n); out.deallocate(); out = q
    }

    /// Decompress one flushed piece; the bytes are valid until the next call.
    public func append(_ src: UnsafeBufferPointer<UInt8>, limit: Int) throws -> UnsafeBufferPointer<UInt8> {
        guard let base = src.baseAddress else { throw RFBError("inflate: empty") }
        if n > 32768 { memmove(out, out + n - 32768, 32768); n = 32768 }
        let start = n, most = start + limit; var b = Bits(p: base, end: base + src.count)
        if !started {
            guard src.count >= 2, src[0] & 15 == 8, (Int(src[0]) << 8 | Int(src[1])) % 31 == 0, src[1] & 32 == 0 else { throw RFBError("inflate: header") }
            b.p += 2; started = true
        }
        // A flush leaves the stream on a byte boundary with nothing behind it.
        while !(b.nb < 8 && b.p == b.end) {
            let final = try b.take(1), type = try b.take(2)
            if type == 0 { try stored(&b, most) } else {
                if type == 3 { throw RFBError("inflate: block type") }
                try type == 2 ? tables(&b) : fixed()
                while try !block(&b, most) {}
            }
            if final == 1 { break }
        }
        return UnsafeBufferPointer(start: out + start, count: n - start)
    }
    private func stored(_ b: inout Bits, _ most: Int) throws {
        _ = try b.take(b.nb & 7); var k = try b.take(16); guard k ^ 0xFFFF == (try b.take(16)) else { throw RFBError("inflate: stored length") }
        guard n + k <= most else { throw RFBError("inflate: more data than allowed") }; grow(k)
        while k > 0, b.nb > 0 { out[n] = UInt8(try b.take(8)); n += 1; k -= 1 }
        guard b.end - b.p >= k else { throw RFBError("inflate: cut short") }
        if k > 0 { memcpy(out + n, b.p, k); n += k; b.p += k }
        if b.nb == 0 { b.bits = 0 }
    }
    private func fixed() throws {
        litT = fixL; distT = fixD; if haveFixed { return }; haveFixed = true
        let l = [UInt8](repeating: 8, count: 144) + [UInt8](repeating: 9, count: 112) + [UInt8](repeating: 7, count: 24) + [UInt8](repeating: 8, count: 8)
        try litT.build(l[...], Inflate.lens); try distT.build([UInt8](repeating: 5, count: 32)[...], Inflate.dists)
    }
    private func tables(_ b: inout Bits) throws {
        let hl = try b.take(5) + 257, hd = try b.take(5) + 1, hc = try b.take(4) + 4
        guard hl <= 286, hd <= 30 else { throw RFBError("inflate: table size") }
        var cl = [UInt8](repeating: 0, count: 19), at = 0, l = [UInt8](repeating: 0, count: hl + hd)
        for i in [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15].prefix(hc) { cl[i] = UInt8(try b.take(3)) }
        try lenT.build(cl[...], Inflate.plain)
        while at < hl + hd {
            let s = Int(try b.symbol(lenT) >> 16); var v = UInt8(0), k = 1
            switch s {
            case 16: guard at > 0 else { throw RFBError("inflate: repeat") }; v = l[at - 1]; k = 3 + (try b.take(2))
            case 17: k = 3 + (try b.take(3))
            case 18: k = 11 + (try b.take(7))
            default: v = UInt8(s)
            }
            guard at + k <= hl + hd else { throw RFBError("inflate: repeat") }
            for _ in 0..<k { l[at] = v; at += 1 }
        }
        litT = ownL; distT = ownD; try litT.build(l[..<hl], Inflate.lens); try distT.build(l[hl...], Inflate.dists)
    }

    /// Runs the fast loop as far as it is safe, then one careful symbol. True at the end of the block.
    private func block(_ s: inout Bits, _ most: Int) throws -> Bool {
        grow(65536)
        var p = s.p, bits = s.bits, nb = s.nb, o = out + n; let first = out, src = s.end - 8, stop = out + min(most, cap - 16) - 258
        let L = litT.fast, D = distT.fast, lm = UInt64(1 << Inflate.wide - 1)
        defer { s.p = p; s.bits = bits; s.nb = nb; n = o - out }
        while p <= src, o <= stop {
            bits |= UInt64(littleEndian: UnsafeRawPointer(p).loadUnaligned(as: UInt64.self)) << UInt64(nb); p += (63 - nb) >> 3; nb |= 56
            var e = L[Int(bits & lm)]
            if e & Inflate.lit != 0 {                                  // up to three literals per refill
                o[0] = UInt8(truncatingIfNeeded: e >> 16); o += 1; bits >>= UInt64(e & 15); nb -= Int(e & 15); e = L[Int(bits & lm)]
                guard e & Inflate.lit != 0 else { continue }
                o[0] = UInt8(truncatingIfNeeded: e >> 16); o += 1; bits >>= UInt64(e & 15); nb -= Int(e & 15); e = L[Int(bits & lm)]
                guard e & Inflate.lit != 0 else { continue }
                o[0] = UInt8(truncatingIfNeeded: e >> 16); o += 1; bits >>= UInt64(e & 15); nb -= Int(e & 15); continue
            }
            if e == 0 { e = try Inflate.long(bits, litT) }
            bits >>= UInt64(e & 15); nb -= Int(e & 15)
            if e & Inflate.lit != 0 { o[0] = UInt8(truncatingIfNeeded: e >> 16); o += 1; continue }
            if e & Inflate.eob != 0 { return true }
            guard e & Inflate.bad == 0 else { throw RFBError("inflate: length") }
            var x = UInt64(e >> 8 & 15); let len = Int(e >> 16) + Int(bits & (1 << x - 1)); bits >>= x; nb -= Int(x)
            var d = D[Int(bits & lm)]; if d == 0 { d = try Inflate.long(bits, distT) }
            guard d & Inflate.bad == 0 else { throw RFBError("inflate: distance") }
            bits >>= UInt64(d & 15); nb -= Int(d & 15)
            x = UInt64(d >> 8 & 15); let back = Int(d >> 16) + Int(bits & (1 << x - 1)); bits >>= x; nb -= Int(x)
            guard back <= o - first else { throw RFBError("inflate: distance") }
            copy(&o, back, len)
        }
        if o - out + 258 + 16 > cap { return false }                    // no room for the longest match: come back after grow()
        s.p = p; s.bits = bits; s.nb = nb; defer { p = s.p; bits = s.bits; nb = s.nb }
        let e = try s.symbol(litT)
        if e & Inflate.lit != 0 { guard o - out < most else { throw RFBError("inflate: more data than allowed") }; o[0] = UInt8(truncatingIfNeeded: e >> 16); o += 1; return false }
        if e & Inflate.eob != 0 { return true }
        guard e & Inflate.bad == 0 else { throw RFBError("inflate: length") }
        let len = Int(e >> 16) + (try s.take(Int(e >> 8 & 15))), d = try s.symbol(distT); guard d & Inflate.bad == 0 else { throw RFBError("inflate: distance") }
        let back = Int(d >> 16) + (try s.take(Int(d >> 8 & 15)))
        guard back <= o - out else { throw RFBError("inflate: distance") }; guard o - out + len <= most else { throw RFBError("inflate: more data than allowed") }
        copy(&o, back, len); return false
    }
    /// May write up to 7 bytes past the end; the buffer always keeps 16 spare.
    @inline(__always) private func copy(_ o: inout UnsafeMutablePointer<UInt8>, _ back: Int, _ len: Int) {
        let e = o + len
        if back >= 8 { var q = o; repeat { UnsafeMutableRawPointer(q).storeBytes(of: UnsafeRawPointer(q - back).loadUnaligned(as: UInt64.self), as: UInt64.self); q += 8 } while q < e }
        else if back == 1 { memset(o, Int32(o[-1]), len) }
        else { var q = o; while q < e { q[0] = q[-back]; q += 1 } }
        o = e
    }
}
extension UInt32 { fileprivate var bitReversed: UInt32 {
    var v = self; v = (v & 0x5555_5555) << 1 | v >> 1 & 0x5555_5555; v = (v & 0x3333_3333) << 2 | v >> 2 & 0x3333_3333; v = (v & 0x0F0F_0F0F) << 4 | v >> 4 & 0x0F0F_0F0F; return v.byteSwapped } }
