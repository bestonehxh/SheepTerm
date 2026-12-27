import Foundation


/// One zlib stream for the life of the connection (RFC 6143 §7.7.6).
final class ZRLEDecoder {
    private let z = Inflate()

    /// `lock` is held only while the picture is written, not for the inflate.
    func decode(_ data: UnsafeBufferPointer<UInt8>, _ r: Rect, into fb: Framebuffer, lock: NSLock) throws {
        // The largest honest rectangle is raw tiles: 3 bytes a pixel + 1 a tile (plain RLE may take 4).
        let limit = r.area * 4 + ((r.w + 63) / 64) * ((r.h + 63) / 64) * 512 + 64
        let o = try z.append(data, limit: limit)
        guard let base = o.baseAddress else { throw RFBError("ZRLE: empty") }
        lock.lock(); defer { lock.unlock() }
        try tiles(base, o.count, r, fb)
    }

    private func tiles(_ base: UnsafePointer<UInt8>, _ n: Int, _ r: Rect, _ fb: Framebuffer) throws {
        var p = base; let end = base + n
        @inline(__always) func need(_ k: Int) throws { if end - p < k { throw RFBError("ZRLE: short tile") } }
        @inline(__always) func pixel() -> UInt32 { // CPIXEL: B, G, R
            let v = UInt32(p[0]) | UInt32(p[1]) << 8 | UInt32(p[2]) << 16 | 0xFF00_0000; p += 3; return v
        }
        @inline(__always) func run() throws -> Int {
            var len = 1
            while true { try need(1); let b = p[0]; p += 1; len += Int(b); if b != 255 { return len } }
        }
        try withUnsafeTemporaryAllocation(of: UInt32.self, capacity: 128) { pal in
            var ty = 0
            while ty < r.h {
                let h = min(64, r.h - ty); var tx = 0
                while tx < r.w {
                    let w = min(64, r.w - tx)
                    let dst = fb.px + (r.y + ty) * fb.width + r.x + tx
                    try need(1); let sub = Int(p[0]); p += 1
                    switch sub {
                    case 0:
                        try need(w * h * 3)
                        for j in 0..<h { let d = dst + j * fb.width; for i in 0..<w { d[i] = pixel() } }
                    case 1:
                        try need(3); fb.fill(r.x + tx, r.y + ty, w, h, pixel())
                    case 2...16:
                        try need(sub * 3); for i in 0..<sub { pal[i] = pixel() }
                        let bits = sub == 2 ? 1 : sub <= 4 ? 2 : 4, mask = (1 << bits) - 1
                        let stride = (w * bits + 7) / 8
                        try need(stride * h)
                        for j in 0..<h {
                            let d = dst + j * fb.width
                            for i in 0..<w {
                                let bit = i * bits, v = Int(p[bit >> 3]) >> (8 - bits - (bit & 7)) & mask
                                guard v < sub else { throw RFBError("ZRLE: palette index") }
                                d[i] = pal[v]
                            }
                            p += stride
                        }
                    case 128, 130...255:
                        let count = sub - 128
                        try need(count * 3); for i in 0..<count { pal[i] = pixel() }
                        var at = 0; let total = w * h
                        while at < total {
                            var c: UInt32, len = 1
                            if count == 0 { try need(3); c = pixel(); len = try run() }
                            else {
                                try need(1); let i = Int(p[0]); p += 1
                                guard i & 127 < count else { throw RFBError("ZRLE: palette index") }
                                c = pal[i & 127]; if i & 128 != 0 { len = try run() }
                            }
                            guard len <= total - at else { throw RFBError("ZRLE: run past the tile") }
                            while len > 0 {
                                let x = at % w, k = min(len, w - x)
                                let d = dst + (at / w) * fb.width + x
                                if k == 1 { d[0] = c } else { d.update(repeating: c, count: k) }
                                at += k; len -= k
                            }
                        }
                    default: throw RFBError("ZRLE: subencoding \(sub)")
                    }
                    tx += w
                }
                ty += h
            }
        }
    }
}
