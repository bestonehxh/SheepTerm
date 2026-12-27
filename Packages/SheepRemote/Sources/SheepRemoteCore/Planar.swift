import Foundation

/// RDP 6.0 bitmap compression (MS-RDPEGDI 3.1.9): 32 bpp, separate planes. Rows go bottom-up in a bitmap update and
/// top-down in the graphics pipeline (`down`). `lock` is the painter's: held for the pixels alone, not while they are worked out.
enum Planar {
    static func decode(_ b: [UInt8], _ from: Int, _ to: Int, w: Int, h: Int, visible: Rect, down: Bool = false, into fb: Framebuffer, under lock: NSLock? = nil, scratch: inout [UInt8]) throws {
        guard from < to, w > 0, h > 0, w * h <= 1 << 24 else { throw RDPError("planar: size") }
        let head = Int(b[from]), rle = head & 16 != 0, noAlpha = head & 32 != 0
        guard head & 15 == 0 else { throw RDPError("planar: reduced colour was not agreed") }
        let size = w * h
        if scratch.count < size * 4 { scratch = [UInt8](repeating: 0, count: size * 4) }
        var p = from + 1
        try b.withUnsafeBufferPointer { s in try scratch.withUnsafeMutableBufferPointer { o in
            for plane in (noAlpha ? 1 : 0)..<4 {
                let pw = w, ph = h, d = o.baseAddress! + plane * size
                if !rle { guard to - p >= pw * ph else { throw RDPError("planar: cut short") }; memcpy(d, s.baseAddress! + p, pw * ph); p += pw * ph; continue }
                for y in 0..<ph {
                    let row = d + y * pw, up = row - pw; var x = 0, last: UInt8 = 0   // y > 0: the difference from the row above
                    while x < pw {
                        guard p < to else { throw RDPError("planar: cut short") }
                        let c = Int(s[p]); p += 1; var raw = c >> 4, run = c & 15
                        if run == 1 { run = 16 + raw; raw = 0 } else if run == 2 { run = 32 + raw; raw = 0 }
                        guard c != 0, x + raw + run <= pw, to - p >= raw else { throw RDPError("planar: run") }
                        if y == 0 {
                            if raw > 0 { memcpy(row + x, s.baseAddress! + p, raw); p += raw; x += raw; last = row[x - 1] }
                            if run > 0 { memset(row + x, Int32(last), run); x += run }
                        } else {
                            for _ in 0..<raw { let v = s[p]; p += 1; last = v >> 1 ^ (0 &- (v & 1)); row[x] = up[x] &+ last; x += 1 }
                            // Most of a desktop is the row above again.
                            if last == 0 { if run > 0 { memcpy(row + x, up + x, run); x += run } } else { for _ in 0..<run { row[x] = up[x] &+ last; x += 1 } }
                        }
                    }
                }
            }
            lock?.lock(); defer { lock?.unlock() }
            let P1 = o.baseAddress! + size, P2 = P1 + size, P3 = P2 + size
            for y in 0..<visible.h {
                let sy = down ? y : h - 1 - y, d = fb.px + (visible.y + y) * fb.width + visible.x
                let i = sy * w; for x in 0..<visible.w { d[x] = 0xFF00_0000 | UInt32(P1[i + x]) << 16 | UInt32(P2[i + x]) << 8 | UInt32(P3[i + x]) }
            }
        } }
    }
}
