import Foundation

/// 15, 16 and 24 bpp bitmaps (MS-RDPBCGR 2.2.9.1.1.3.1.2): raw, or the interleaved run-length code of 3.1.9. For servers
/// whose policy holds the colour down; everyone else sends 32 bpp.
enum Interleaved {
    static func decode(_ b: [UInt8], _ from: Int, _ to: Int, w: Int, h: Int, bpp: Int, compressed: Bool, visible: Rect, into fb: Framebuffer, under lock: NSLock? = nil, scratch px: inout [UInt32]) throws {
        guard w > 0, h > 0, w * h <= 1 << 24 else { throw RDPError("bitmap: size") }
        let bytes = bpp == 24 ? 3 : 2, total = w * h, white: UInt32 = bpp == 24 ? 0xFF_FFFF : bpp == 16 ? 0xFFFF : 0x7FFF
        if px.count < total { px = [UInt32](repeating: 0, count: total) }
        var p = from, n = 0
        func byte() throws -> Int { guard p < to else { throw RDPError("bitmap: cut short") }; p += 1; return Int(b[p - 1]) }
        func pixel() throws -> UInt32 {
            guard to - p >= bytes else { throw RDPError("bitmap: cut short") }
            defer { p += bytes }; return UInt32(b[p]) | UInt32(b[p + 1]) << 8 | (bytes == 3 ? UInt32(b[p + 2]) << 16 : 0)
        }
        if !compressed {
            let row = (w * bytes + 3) / 4 * 4                             // rows end on four bytes
            guard to - p >= row * h else { throw RDPError("bitmap: cut short") }
            for y in 0..<h { p = from + y * row; for x in 0..<w { px[y * w + x] = try pixel() } }
        } else {
            var fg = white, afterBackground = false, inFirst = true
            while p < to {
                let first = n < w; if inFirst, !first { inFirst = false; afterBackground = false }
                func put(_ v: UInt32) { px[n] = v; n += 1 }
                /// The background is the row above, black in the first row.
                func above() -> UInt32 { first ? 0 : px[n - w] }
                func room(_ k: Int) throws { guard k <= total - n else { throw RDPError("bitmap: run past the end") } }
                let c = try byte(); var kind = c >> 5, len = 0, setFg = false
                switch c {
                case 0x00..<0xA0: len = c & 31; if len == 0 { len = try byte() + (kind == 2 ? 1 : 32) } else if kind == 2 { len *= 8 }
                case 0xC0..<0xF0:
                    len = c & 15; kind = c >> 4 == 0xC ? 1 : c >> 4 == 0xD ? 2 : 5; setFg = kind != 5
                    if len == 0 { len = try byte() + (kind == 2 ? 1 : 16) } else if kind == 2 { len *= 8 }
                case 0xF0...0xF4, 0xF6...0xF8:
                    len = try byte(); len |= try byte() << 8; kind = [0, 1, 2, 3, 4, 0, 1, 2, 5][c - 0xF0]; setFg = c == 0xF6 || c == 0xF7
                case 0xF9, 0xFA:
                    try room(8); let mask = c == 0xF9 ? 3 : 5; for i in 0..<8 { put(above() ^ (mask >> i & 1 == 1 ? fg : 0)) }; afterBackground = false; continue
                case 0xFD: try room(1); put(white); afterBackground = false; continue
                case 0xFE: try room(1); put(0); afterBackground = false; continue
                default: throw RDPError("bitmap: code \(c)")
                }
                if setFg { fg = try pixel() }
                try room(kind == 5 ? len * 2 : len)
                // Two background runs in a row have one foreground pixel between them.
                if kind == 0 { for i in 0..<len { put(above() ^ (i == 0 && afterBackground ? fg : 0)) }; afterBackground = true; continue }
                afterBackground = false
                switch kind {
                case 1: for _ in 0..<len { put(above() ^ fg) }
                case 2: var mask = 0; for i in 0..<len { if i & 7 == 0 { mask = try byte() }; put(above() ^ (mask >> (i & 7) & 1 == 1 ? fg : 0)) }
                case 3: let a = try pixel(); for _ in 0..<len { put(a) }
                case 4: for _ in 0..<len { put(try pixel()) }
                default: let a = try pixel(), z = try pixel(); for _ in 0..<len { put(a); put(z) }
                }
            }
            guard n == total else { throw RDPError("bitmap: cut short") }
        }
        lock?.lock(); defer { lock?.unlock() }
        func five(_ v: UInt32) -> UInt32 { (v & 31) << 3 | (v & 31) >> 2 }
        for y in 0..<visible.h {
            let s = (h - 1 - y) * w, d = fb.px + (visible.y + y) * fb.width + visible.x
            for x in 0..<visible.w {
                let v = px[s + x]
                switch bpp {
                case 24: d[x] = 0xFF00_0000 | v
                case 16: d[x] = 0xFF00_0000 | five(v >> 11) << 16 | ((v >> 5 & 63) << 2 | (v >> 9 & 3)) << 8 | five(v)
                default: d[x] = 0xFF00_0000 | five(v >> 10) << 16 | five(v >> 5) << 8 | five(v)
                }
            }
        }
    }
}
