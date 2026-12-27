import Foundation

/// RDP 8.0 bulk decompression (MS-RDPEGFX 2.2.5, 3.1.9.1): the wrapper of everything on the graphics channel.
/// One history for the whole connection; a segment that breaks the rules ends the session.
final class Zgfx {
    private static let size = 2_500_000
    private let history = UnsafeMutablePointer<UInt8>.allocate(capacity: Zgfx.size)
    private var cursor = 0
    init() { history.initialize(repeating: 0, count: Zgfx.size) }
    deinit { history.deallocate() }

    /// What nine bits begin with: bits used, then a literal or a match of `base` + `extra` more bits.
    private struct Token { var bits: UInt8 = 0, match = false, extra: UInt8 = 0, base: Int32 = 0 }
    private static let table: [Token] = {
        var t = [Token](repeating: Token(), count: 512)
        func put(_ code: Int, _ bits: Int, _ k: Token) { var k = k; k.bits = UInt8(bits); for i in 0..<(1 << (9 - bits)) { t[code << (9 - bits) | i] = k } }
        for v in 0..<256 { put(v, 9, Token(base: Int32(v))) }
        for (c, n, v) in [(24, 5, 0), (25, 5, 1), (52, 6, 2), (53, 6, 3), (54, 6, 0xFF)] { put(c, n, Token(base: Int32(v))) }
        for (i, v) in [4, 5, 6, 7, 8, 9, 0xA, 0xB, 0x3A, 0x3B, 0x3C, 0x3D, 0x3E, 0x3F, 0x40, 0x80].enumerated() { put(110 + i, 7, Token(base: Int32(v))) }
        for (i, v) in [0xC, 0x38, 0x39, 0x66].enumerated() { put(252 + i, 8, Token(base: Int32(v))) }
        for (c, n, x, b) in [(17, 5, 5, 0), (18, 5, 7, 32), (19, 5, 9, 160), (20, 5, 10, 672), (21, 5, 12, 1696), (44, 6, 14, 5792), (45, 6, 15, 22176),
                             (92, 7, 18, 54944), (93, 7, 20, 317088), (188, 8, 20, 1365664), (189, 8, 21, 2414240)] { put(c, n, Token(match: true, extra: UInt8(x), base: Int32(b))) }
        return t
    }()

    /// One whole RDP_SEGMENTED_DATA; never more than `limit` bytes out.
    func decompress(_ d: inout In, limit: Int) throws -> [UInt8] {
        let kind = try d.u8(); var out: [UInt8] = []
        if kind == 0xE0 { out.reserveCapacity(min(limit, d.left * 3)); try segment(d.b, d.at, d.end, &out); d.at = d.end; return out }
        guard kind == 0xE1 else { throw RDPError("graphics: segment kind") }
        let n = try d.le16(), total = try d.le32(); guard total <= limit, total <= n * 65535 else { throw RDPError("graphics: size") }
        out.reserveCapacity(total)
        for _ in 0..<n { let s = try d.sub(try d.le32()); try segment(s.b, s.at, s.end, &out); if out.count > total { break } }
        guard out.count == total else { throw RDPError("graphics: size") }
        return out
    }

    private func segment(_ b: [UInt8], _ from: Int, _ to: Int, _ out: inout [UInt8]) throws {
        guard from < to else { throw RDPError("graphics: empty segment") }
        let head = b[from]; guard head & 15 == 4 else { throw RDPError("graphics: compression kind") }
        let start = out.count, room = 65535
        try b.withUnsafeBufferPointer { all in
            let s = all.baseAddress!
            if head & 0x20 == 0 {
                let n = to - from - 1; guard n <= room else { throw RDPError("graphics: segment too long") }
                out.append(contentsOf: UnsafeBufferPointer(start: s + from + 1, count: n)); remember(s + from + 1, n); return
            }
            guard to - from >= 2 else { throw RDPError("graphics: empty segment") }
            var left = (to - from - 2) * 8 - Int(s[to - 1] & 7), p = from + 1, acc: UInt64 = 0, have = 0
            let last = to - 1
            func fill() { while have <= 56 { acc = acc << 8 | (p < last ? UInt64(s[p]) : 0); p += 1; have += 8 } }
            func bits(_ n: Int) throws -> Int {
                if n == 0 { return 0 }
                left -= n; if left < 0 { throw RDPError("graphics: cut short") }
                if have < n { fill() }; have -= n; return Int(truncatingIfNeeded: acc >> UInt64(have)) & ((1 << n) - 1)     // the top bit may be set
            }
            try Zgfx.table.withUnsafeBufferPointer { table in
                try out.withUnsafeTemporary(room) { o in
                    var n = 0
                    while left > 0 {
                        if have < 9 { fill() }
                        let t = table[Int(truncatingIfNeeded: acc >> UInt64(have - 9)) & 511]
                        guard t.bits > 0 else { throw RDPError("graphics: reserved code") }
                        have -= Int(t.bits); left -= Int(t.bits); if left < 0 { throw RDPError("graphics: cut short") }
                        if !t.match { guard n < room else { throw RDPError("graphics: segment too long") }; let v = UInt8(truncatingIfNeeded: t.base); o[n] = v; n += 1; history[cursor] = v; cursor += 1; if cursor == Zgfx.size { cursor = 0 }; continue }
                        let distance = Int(t.base) + (try bits(Int(t.extra)))
                        if distance == 0 {                              // a run as it is, from the next whole byte
                            let count = try bits(15), skip = have & 7; have -= skip; left -= skip
                            guard n + count <= room, left >= count * 8 else { throw RDPError("graphics: cut short") }
                            let at = p - have / 8; memcpy(o + n, s + at, count); remember(s + at, count); n += count
                            p = at + count; have = 0; acc = 0; left -= count * 8; continue
                        }
                        guard distance <= Zgfx.size else { throw RDPError("graphics: distance") }
                        var ones = 0; while try bits(1) == 1 { ones += 1; if ones > 14 { throw RDPError("graphics: length") } }
                        let count = ones == 0 ? 3 : (2 << ones) + (try bits(ones + 1))
                        guard n + count <= room else { throw RDPError("graphics: segment too long") }
                        var from = cursor - distance; if from < 0 { from += Zgfx.size }
                        if distance >= count, from + count <= Zgfx.size, cursor + count <= Zgfx.size {
                            memcpy(o + n, history + from, count); memcpy(history + cursor, o + n, count); n += count; cursor += count; if cursor == Zgfx.size { cursor = 0 }
                        } else {
                            for _ in 0..<count { let v = history[from]; from += 1; if from == Zgfx.size { from = 0 }; o[n] = v; n += 1; history[cursor] = v; cursor += 1; if cursor == Zgfx.size { cursor = 0 } }
                        }
                    }
                    return n
                }
            }
        }
        guard out.count - start <= room else { throw RDPError("graphics: segment too long") }
    }
    private func remember(_ s: UnsafePointer<UInt8>, _ n: Int) {
        let a = min(n, Zgfx.size - cursor); memcpy(history + cursor, s, a); if n > a { memcpy(history, s + a, n - a) }
        cursor = (cursor + n) % Zgfx.size
    }
}
private extension Array where Element == UInt8 {
    /// Room for `n` more bytes that `f` fills; it returns how many it used.
    mutating func withUnsafeTemporary(_ n: Int, _ f: (UnsafeMutablePointer<UInt8>) throws -> Int) throws {
        try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: n) { p in
            let used = try f(p.baseAddress!); append(contentsOf: UnsafeBufferPointer(start: p.baseAddress!, count: used))
        }
    }
}
