import Foundation

/// ClearCodec (MS-RDPEGFX 2.2.4.1): text and flat areas, without loss. Decodes straight into the surface; the caches
/// belong to the connection.
final class ClearCodec {
    private static let tall = 52, bars = 32768, shorts = 16384
    // Flat stores: pages nobody writes cost nothing.
    private let bar = UnsafeMutablePointer<UInt32>.allocate(capacity: ClearCodec.bars * ClearCodec.tall), barLength = UnsafeMutablePointer<UInt8>.allocate(capacity: ClearCodec.bars)
    private let short = UnsafeMutablePointer<UInt32>.allocate(capacity: ClearCodec.shorts * ClearCodec.tall), shortLength = UnsafeMutablePointer<UInt8>.allocate(capacity: ClearCodec.shorts)
    private var barAt = 0, shortAt = 0, glyphs = [Int: [UInt32]](), nsc = NSCodec()
    init() { barLength.initialize(repeating: 0, count: ClearCodec.bars); shortLength.initialize(repeating: 0, count: ClearCodec.shorts) }
    deinit { bar.deallocate(); barLength.deallocate(); short.deallocate(); shortLength.deallocate() }

    /// `r` lies inside `fb` (the caller has seen to it).
    func decode(_ d: inout In, _ r: Rect, into fb: Framebuffer, stop: () -> Bool = { false }) throws {
        let flags = try d.u8(); _ = try d.u8()
        if flags & 4 != 0 { barAt = 0; shortAt = 0 }
        var glyph = -1
        if flags & 1 != 0 { glyph = try d.le16(); guard glyph < 4000, r.area <= 1024 else { throw RDPError("clear: glyph") } }
        if flags & 2 != 0 {
            guard glyph >= 0 else { throw RDPError("clear: glyph") }
            guard let g = glyphs[glyph], g.count >= r.area else { throw RDPError("clear: unknown glyph") }
            g.withUnsafeBufferPointer { g in for y in 0..<r.h { memcpy(fb.px + (r.y + y) * fb.width + r.x, g.baseAddress! + y * r.w, r.w * 4) } }
            return
        }
        if d.left > 0 {
            let a = try d.le32(), b = try d.le32(), c = try d.le32()
            if a > 0 { var s = try d.sub(a); try residual(&s, r, fb) }
            if b > 0 { var s = try d.sub(b); try bands(&s, r, fb) }
            if c > 0 { var s = try d.sub(c); try subcodecs(&s, r, fb, stop) }
        }
        if glyph >= 0 {
            var g = [UInt32](); g.reserveCapacity(r.area)
            for y in 0..<r.h { g.append(contentsOf: UnsafeBufferPointer(start: fb.px + (r.y + y) * fb.width + r.x, count: r.w)) }
            glyphs[glyph] = g
        }
    }
    @inline(__always) private func colour(_ d: inout In) throws -> UInt32 {
        try d.need(3); d.at += 3; return 0xFF00_0000 | UInt32(d.b[d.at - 1]) << 16 | UInt32(d.b[d.at - 2]) << 8 | UInt32(d.b[d.at - 3])
    }
    @inline(__always) private func run(_ d: inout In) throws -> Int { var n = try d.u8(); if n == 255 { n = try d.le16(); if n == 65535 { n = try d.le32() } }; return n }

    private func residual(_ d: inout In, _ r: Rect, _ fb: Framebuffer) throws {
        var at = 0; let all = r.area
        while d.left > 0 {
            let c = try colour(&d); var n = try run(&d); guard n <= all - at else { throw RDPError("clear: run") }
            while n > 0 { let x = at % r.w, k = min(n, r.w - x); (fb.px + (r.y + at / r.w) * fb.width + r.x + x).update(repeating: c, count: k); at += k; n -= k }
        }
    }

    private func bands(_ d: inout In, _ r: Rect, _ fb: Framebuffer) throws {
        let tall = ClearCodec.tall
        while d.left > 0 {
            let x0 = try d.le16(), x1 = try d.le16(), y0 = try d.le16(), y1 = try d.le16(), back = try colour(&d), h = y1 - y0 + 1
            guard x1 >= x0, x1 < r.w, h > 0, h <= tall, y1 < r.h else { throw RDPError("clear: band") }
            for x in x0...x1 {
                let head = try d.le16(); let slot: Int
                if head & 0x8000 != 0 {
                    slot = head & 0x7FFF
                    // Shorter than this band (it was never sent, or for another height): the rest is background.
                    let have = Int(barLength[slot]); if have < h { (bar + slot * tall + have).update(repeating: back, count: h - have); barLength[slot] = UInt8(h) }
                } else {
                    let s: Int, on: Int
                    if head & 0x4000 != 0 { s = head & 0x3FFF; on = try d.u8() }
                    else {
                        on = head & 255; let n = (head >> 8 & 63) - on; guard n >= 0, n <= tall else { throw RDPError("clear: short bar") }
                        s = shortAt; let p = short + s * tall; for i in 0..<n { p[i] = try colour(&d) }
                        shortLength[s] = UInt8(n); shortAt = (shortAt + 1) % ClearCodec.shorts
                    }
                    let n = Int(shortLength[s]); guard on <= h, on + n <= h else { throw RDPError("clear: short bar") }
                    slot = barAt; barAt = (barAt + 1) % ClearCodec.bars; barLength[slot] = UInt8(h)
                    let b = bar + slot * tall; b.update(repeating: back, count: h); (b + on).update(from: short + s * tall, count: n)
                }
                var o = fb.px + (r.y + y0) * fb.width + r.x + x; let b = bar + slot * tall
                for i in 0..<h { o.pointee = b[i]; if i + 1 < h { o += fb.width } }
            }
        }
    }

    private func subcodecs(_ d: inout In, _ r: Rect, _ fb: Framebuffer, _ stop: () -> Bool) throws {
        var painted = 0
        while d.left > 0 {
            let x = try d.le16(), y = try d.le16(), w = try d.le16(), h = try d.le16(), n = try d.le32(), id = try d.u8(); var s = try d.sub(n)
            guard x + w <= r.w, y + h <= r.h else { throw RDPError("clear: outside") }
            if w == 0 || h == 0 { continue }; if stop() { return }
            // Real ones lie side by side: a few bytes must not keep the decoder busy for ever.
            painted += w * h; guard painted <= 4 * r.area + 65536 else { throw RDPError("clear: too much") }
            let to = Rect(r.x + x, r.y + y, w, h)
            switch id {
            case 0:
                try s.need(w * h * 3)
                for j in 0..<h { let o = fb.px + (to.y + j) * fb.width + to.x; for i in 0..<w { o[i] = try colour(&s) } }
            case 1: try nsc.decode(&s, to, into: fb)
            case 2: try rlex(&s, to, fb)
            default: throw RDPError("clear: codec \(id)")
            }
        }
    }

    private func rlex(_ d: inout In, _ r: Rect, _ fb: Framebuffer) throws {
        let count = try d.u8(); guard count >= 1, count <= 127 else { throw RDPError("clear: palette") }
        var palette = [UInt32](); for _ in 0..<count { palette.append(try colour(&d)) }
        let bits = count < 2 ? 1 : Int.bitWidth - (count - 1).leadingZeroBitCount, mask = (1 << bits) - 1
        var at = 0; let all = r.area
        func put(_ c: UInt32, _ n: Int) { var n = n; while n > 0 { let x = at % r.w, k = min(n, r.w - x); (fb.px + (r.y + at / r.w) * fb.width + r.x + x).update(repeating: c, count: k); at += k; n -= k } }
        while d.left > 0 {
            let v = try d.u8(), stop = v & mask, depth = v >> bits, n = try run(&d), first = stop - depth
            guard first >= 0, stop < count, n <= all - at, depth + 1 <= all - at - n else { throw RDPError("clear: run") }
            put(palette[first], n); for i in first...stop { put(palette[i], 1) }
        }
    }
}

/// NSCodec (MS-RDPNSC): photographs inside ClearCodec.
struct NSCodec {
    private var planes: [UInt8] = []
    mutating func decode(_ d: inout In, _ r: Rect, into fb: Framebuffer) throws {
        let sizes = [try d.le32(), try d.le32(), try d.le32(), try d.le32()], loss = try d.u8(), sub = try d.u8() != 0; try d.skip(2)
        guard (1...7).contains(loss), r.area <= 1 << 24 else { throw RDPError("nsc: header") }
        let lw = sub ? (r.w + 7) & ~7 : r.w, cw = sub ? lw / 2 : lw, ch = sub ? (r.h + 1) / 2 : r.h, luma = lw * r.h, chroma = cw * ch
        if planes.count < luma + 2 * chroma { planes = [UInt8](repeating: 0, count: luma + 2 * chroma) }
        var at = 0
        for (i, n) in [luma, chroma, chroma].enumerated() { var s = try d.sub(sizes[i]); try NSCodec.plane(&s, n, &planes, at); at += n }
        planes.withUnsafeBufferPointer { p in
            let Y = p.baseAddress!, O = Y + luma, G = O + chroma, k = sub ? 1 : 0
            @inline(__always) func clip(_ v: Int32) -> UInt32 { UInt32(v < 0 ? 0 : v > 255 ? 255 : v) }
            for y in 0..<r.h {
                let o = fb.px + (r.y + y) * fb.width + r.x, l = Y + y * lw, a = O + (y >> k) * cw, b = G + (y >> k) * cw
                for x in 0..<r.w {
                    // The planes hold Co and Cg shifted right; half of each is what the formula wants.
                    let c = Int32(l[x]), co = Int32(Int8(truncatingIfNeeded: Int32(a[x >> k]) << Int32(loss - 1))), cg = Int32(Int8(truncatingIfNeeded: Int32(b[x >> k]) << Int32(loss - 1)))
                    o[x] = 0xFF00_0000 | clip(c + co - cg) << 16 | clip(c + cg) << 8 | clip(c - co - cg)
                }
            }
        }
    }
    static func plane(_ d: inout In, _ n: Int, _ o: inout [UInt8], _ base: Int) throws {
        guard d.left <= n else { throw RDPError("nsc: plane") }
        if d.left == n { o.replaceSubrange(base..<(base + n), with: d.b[d.at..<d.end]); return }
        guard n >= 4 else { throw RDPError("nsc: plane") }
        var at = 0
        while at < n - 4 {
            let v = try d.u8(); try d.need(1)
            guard d.left > 4, d.b[d.at] == v else { o[base + at] = UInt8(v); at += 1; continue }
            d.at += 1; var k = try d.u8(); if k == 255 { k = try d.le32() } else { k += 2 }
            guard k <= n - 4 - at else { throw RDPError("nsc: run") }
            for i in 0..<k { o[base + at + i] = UInt8(v) }; at += k
        }
        for i in 0..<4 { o[base + at + i] = UInt8(try d.u8()) }
    }
}
