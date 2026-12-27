import Foundation

/// The pointer shapes RDP sends (MS-RDPBCGR 2.2.9.1.1.4): colours and a mask, both bottom row first; the one-bit ones of Windows
/// come top row first, whatever the document says.
final class Pointers {
    /// As many as the capability says.
    static let count = 21
    private var kept: [Int: PointerShape] = [:]

    /// The shape to show now; nil = the Mac's own arrow, no width = none.
    func shape(_ d: inout In, deep: Bool) throws -> PointerShape? {
        let bpp = deep ? try d.le16() : 24, slot = try d.le16()
        let hx = try d.le16(), hy = try d.le16(), w = try d.le16(), h = try d.le16(), masks = try d.le16(), colours = try d.le16()
        guard w <= PointerShape.most, h <= PointerShape.most else { throw RDPError("pointer size") }
        let c = try d.take(colours), m = try d.take(masks)
        let s = Self.picture(w, h, hx, hy, bpp, c, m); if slot < Self.count { kept[slot] = s }
        return s
    }
    func cached(_ d: inout In) throws -> PointerShape? { kept[try d.le16()] }

    /// Nil = a form no server uses at our colour depth: the arrow.
    static func picture(_ w: Int, _ h: Int, _ hx: Int, _ hy: Int, _ bpp: Int, _ c: [UInt8], _ m: [UInt8]) -> PointerShape? {
        // The document has one-bit colours in rows of whole 4 bytes, Windows sends 2: the length tells.
        let mrow = (w + 15) / 16 * 2, wide = (w + 31) / 32 * 4, row = bpp == 1 && c.count == wide * h ? wide : (w * bpp + 15) / 16 * 2
        guard [1, 16, 24, 32].contains(bpp), w > 0, h > 0, c.count >= row * h, m.isEmpty || m.count >= mrow * h else { return nil }
        // Older programs leave the opacity empty and use the mask.
        let opacity = bpp == 32 && (0..<(w * h)).contains { c[$0 / w * row + $0 % w * 4 + 3] != 0 }
        var px = [UInt8](repeating: 0, count: w * h * 4), turned: [Int] = []
        for y in 0..<h { for x in 0..<w {
            let line = bpp == 1 ? y : h - 1 - y, from = line * row, o = (y * w + x) * 4, b, g, r, a: Int
            let clear = !m.isEmpty && m[line * mrow + x / 8] & (0x80 >> (x % 8)) != 0
            switch bpp {
            case 1: let v = c[from + x / 8] & (0x80 >> (x % 8)) != 0 ? 255 : 0; (b, g, r) = (v, v, v)
            case 16: let v = Int(c[from + x * 2]) | Int(c[from + x * 2 + 1]) << 8; (b, g, r) = ((v & 31) * 255 / 31, (v >> 5 & 63) * 255 / 63, (v >> 11) * 255 / 31)
            default: let i = from + x * bpp / 8; (b, g, r) = (Int(c[i]), Int(c[i + 1]), Int(c[i + 2]))
            }
            if opacity { a = Int(c[from + x * 4 + 3]) } else if !clear { a = 255 }
            else { if b | g | r != 0 { turned.append(y * w + x) }; continue }
            for (k, v) in [b, g, r].enumerated() { px[o + k] = UInt8(v * a / 255) }; px[o + 3] = UInt8(a)
        } }
        // "Turn what is under it around", as the text bar does, which a Mac's pointer cannot: black with a white edge shows anywhere.
        for i in turned { px[i * 4 + 3] = 255 }
        for i in turned { for dy in -1...1 { for dx in -1...1 {
            let x = i % w + dx, y = i / w + dy; guard x >= 0, y >= 0, x < w, y < h, px[(y * w + x) * 4 + 3] == 0 else { continue }
            for k in 0..<4 { px[(y * w + x) * 4 + k] = 255 }
        } } }
        return PointerShape(width: w, height: h, hotX: min(hx, w - 1), hotY: min(hy, h - 1), pixels: px)
    }
}
