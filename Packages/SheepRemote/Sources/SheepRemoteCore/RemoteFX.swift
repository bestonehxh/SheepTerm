import Dispatch
import Foundation

/// RemoteFX (MS-RDPRFX) and its progressive form (MS-RDPEGFX 2.2.4.2, 3.3.8.2): 64 x 64 tiles of wavelet coefficients,
/// a rough picture first and the missing bits after it. 11.5 fixed point.
enum RemoteFX {
    /// MSB first; past the end it reads zeros, which both decoders take as "nothing but zeros from here on".
    struct Bits {
        var p: UnsafePointer<UInt8>, end: UnsafePointer<UInt8>, acc: UInt64 = 0, have = 0
        init(_ p: UnsafePointer<UInt8>, _ n: Int) { self.p = p; end = p + n }
        @inline(__always) mutating func fill() { while have <= 56 { acc = acc << 8 | (p < end ? UInt64(p.pointee) : 0); p += 1; have += 8 } }
        @inline(__always) mutating func get(_ n: Int) -> Int32 {
            if n == 0 { return 0 }; if have < n { fill() }
            have -= n; return Int32(truncatingIfNeeded: (acc >> UInt64(have)) & ((1 << UInt64(n)) - 1))
        }
        /// Ones up to the next zero, which is taken too.
        @inline(__always) mutating func ones() -> Int {
            var n = 0
            while true {
                if have < 32 { fill() }
                let k = (~(acc << UInt64(64 - have))).leadingZeroBitCount
                if k < have { have -= k + 1; return n + k }
                n += have; have = 0
            }
        }
    }

    /// `n` coefficients (MS-RDPRFX 3.1.8.1.7.3.1); `add` puts them on top of what is there.
    static func rlgr(_ s: UnsafePointer<UInt8>, _ count: Int, three: Bool, _ o: UnsafeMutablePointer<Int16>, _ n: Int) {
        var b = Bits(s, count), k = 1, kp = 8, kr = 1, krp = 8, at = 0
        @inline(__always) func step(_ v: inout Int, _ d: Int) -> Int { v = min(80, max(0, v + d)); return v >> 3 }
        @inline(__always) func golomb() -> Int32 {
            let ones = b.ones(), m = Int32(truncatingIfNeeded: ones << kr) | b.get(kr)
            if ones == 0 { kr = step(&krp, -2) } else if ones != 1 { kr = step(&krp, ones) }
            return m
        }
        @inline(__always) func signed(_ m: Int32) -> Int16 { Int16(truncatingIfNeeded: m & 1 != 0 ? -((m &+ 1) >> 1) : m >> 1) }
        o.update(repeating: 0, count: n)
        while at < n {
            if k > 0 {
                while b.get(1) == 0 { at += 1 << k; k = step(&kp, 4); if at >= n { return } }
                at += Int(b.get(k)); if at >= n { return }
                let minus = b.get(1) != 0, m = golomb() &+ 1
                o[at] = Int16(truncatingIfNeeded: minus ? 0 &- m : m); at += 1; k = step(&kp, -6)
            } else {
                let m = golomb()
                if !three { o[at] = signed(m); at += 1; k = step(&kp, m == 0 ? 3 : -3) } else {
                    let bits = m <= 0 ? 0 : 32 - m.leadingZeroBitCount, v = b.get(bits), w = m &- v
                    if v != 0, w != 0 { k = step(&kp, -6) } else if v == 0, w == 0 { k = step(&kp, 6) }
                    o[at] = signed(v); at += 1; if at < n { o[at] = signed(w); at += 1 }
                }
            }
        }
    }

    struct Band { let at, w, h: Int }
    /// HL1, LH1, HH1, HL2, LH2, HH2, HL3, LH3, HH3, LL3, one after the other.
    static let plain = bands([(32, 32), (16, 16), (8, 8)]), extrapolated = bands([(33, 31), (17, 16), (9, 8)])
    private static func bands(_ l: [(Int, Int)]) -> [Band] {
        var r: [Band] = [], at = 0
        func add(_ w: Int, _ h: Int) { r.append(Band(at: at, w: w, h: h)); at += w * h }
        for (low, high) in l { add(high, low); add(low, high); add(high, high) }; add(l[2].0, l[2].0); return r
    }

    /// Three levels back to 64 x 64. `c` = the coefficients in band order, already scaled; `o` = 4096 results; `t` = 65 * 65 * 2 of room.
    static func inverse(_ c: UnsafePointer<Int16>, _ bands: [Band], _ o: UnsafeMutablePointer<Int16>, _ t: UnsafeMutablePointer<Int16>) {
        // The low band of the next level is built in `low`, tight rows.
        let low = t, mid = t + 33 * 33
        low.update(from: c + bands[9].at, count: bands[9].w * bands[9].h)
        for level in stride(from: 2, through: 0, by: -1) {
            let hl = bands[level * 3], lh = bands[level * 3 + 1], hh = bands[level * 3 + 2], nl = hl.h, nh = lh.h
            let size = level == 0 ? 64 : nl + nh, out = level == 0 ? o : low
            // Rows: the low and the high half side by side.
            for y in 0..<nl { row(low + y * nl, c + hl.at + y * nh, nl, nh, mid + y * size, size) }
            for y in 0..<nh { row(c + lh.at + y * nl, c + hh.at + y * nh, nl, nh, mid + (nl + y) * size, size) }
            // Columns, a whole row at a time.
            let L = mid, H = mid + nl * size
            for n in 0..<nl where 2 * n < size {
                let l = L + n * size, a = H + min(max(0, n - 1), nh - 1) * size, b = H + min(n, nh - 1) * size, d = out + 2 * n * size
                // Reduce-Extrapolate, first level: the 32nd high row is zero.
                if nl == 33, n == 31 { for x in 0..<size { d[x] = l[x] &- ((a[x] &+ 1) >> 1) } } else { for x in 0..<size { d[x] = l[x] &- Int16(truncatingIfNeeded: (Int32(a[x]) + Int32(b[x]) + 1) >> 1) } }
            }
            var last: UnsafeMutablePointer<Int16>?
            if nl == 33 { last = mid + 64 * 64; let l = L + 32 * size; last!.update(from: l, count: size) }
            for n in 0..<(size / 2) {
                let a = out + 2 * n * size, d = a + size, next = 2 * n + 2, b = next < size ? out + next * size : last ?? a
                if n < nh { let h = H + n * size; for x in 0..<size { d[x] = (h[x] &<< 1) &+ Int16(truncatingIfNeeded: (Int32(a[x]) + Int32(b[x])) >> 1) } }
                else { for x in 0..<size { d[x] = Int16(truncatingIfNeeded: (Int32(a[x]) + Int32(b[x])) >> 1) } }
            }
        }
    }
    @inline(__always) private static func row(_ l: UnsafePointer<Int16>, _ h: UnsafePointer<Int16>, _ nl: Int, _ nh: Int, _ o: UnsafeMutablePointer<Int16>, _ size: Int) {
        @inline(__always) func high(_ n: Int) -> Int32 { nl == 33 && n >= 31 ? 0 : Int32(h[n < 0 ? 0 : n >= nh ? nh - 1 : n]) }
        var even = Int32(l[0]) - ((high(0) + high(0) + 1) >> 1); o[0] = Int16(truncatingIfNeeded: even)
        for n in 0..<(size / 2) {
            let e: Int32
            if n + 1 < nl { e = Int32(l[n + 1]) - ((high(n) + high(n + 1) + 1) >> 1); if 2 * n + 2 < size { o[2 * n + 2] = Int16(truncatingIfNeeded: e) } } else { e = even }
            o[2 * n + 1] = Int16(truncatingIfNeeded: 2 * high(n) + ((even + e) >> 1)); even = e
        }
    }

    /// The four-bit shifts of one component, in band order.
    typealias Shifts = [UInt8]
    /// Five bytes, low half first. `swapped`: plain RemoteFX lists LH before HL.
    static func shifts(_ d: inout In, swapped: Bool) throws -> Shifts {
        var v = [UInt8](); for _ in 0..<5 { let b = UInt8(try d.u8()); v += [b & 15, b >> 4] }
        let (ll3, a3, b3, hh3, a2, b2, hh2, a1, b1, hh1) = (v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7], v[8], v[9])
        return swapped ? [b1, a1, hh1, b2, a2, hh2, b3, a3, hh3, ll3] : [a1, b1, hh1, a2, b2, hh2, a3, b3, hh3, ll3]
    }

    /// Y, Cb and Cr of 64 x 64 into BGRX (3.1.8.2.5), only what the rectangles show.
    static func colours(_ y: UnsafePointer<Int16>, _ cb: UnsafePointer<Int16>, _ cr: UnsafePointer<Int16>, _ o: UnsafeMutablePointer<UInt32>) {
        for i in 0..<4096 {
            let l = (Int32(y[i]) + 4096) << 14, b = Int32(cb[i]), r = Int32(cr[i]), half: Int32 = 1 << 18
            let R = (l + 22979 * r + half) >> 19, G = (l - 5632 * b - 11705 * r + half) >> 19, B = (l + 28998 * b + half) >> 19
            o[i] = 0xFF00_0000 | UInt32(truncatingIfNeeded: min(255, max(0, R))) << 16 | UInt32(truncatingIfNeeded: min(255, max(0, G))) << 8 | UInt32(truncatingIfNeeded: min(255, max(0, B)))
        }
    }

    /// What one worker needs, kept between tiles.
    struct Room {
        let c = UnsafeMutablePointer<Int16>.allocate(capacity: 4096 * 5 + 33 * 33 + 65 * 65), px = UnsafeMutablePointer<UInt32>.allocate(capacity: 4096)
        func free() { c.deallocate(); px.deallocate() }
    }
    /// Scaled coefficients of three components → pixels in `room.px`.
    static func paint(_ q: UnsafePointer<Int16>, _ shifts: [Shifts], _ bands: [Band], _ room: Room) {
        let scaled = room.c + 4096 * 3, t = room.c + 4096 * 4
        for k in 0..<3 {
            for (i, b) in bands.enumerated() {
                let s = Int16(max(0, Int(shifts[k][i]) - 1)), from = q + k * 4096 + b.at, to = scaled + b.at
                for j in 0..<(b.w * b.h) { to[j] = from[j] &<< s }
            }
            inverse(scaled, bands, room.c + k * 4096, t)
        }
        colours(room.c, room.c + 4096, room.c + 8192, room.px)
    }
    /// Every tile is held against every rectangle of its region.
    static let mostRects = 4096
    /// The part of a tile at (`x`, `y`) that the rectangles let through.
    static func blit(_ px: UnsafePointer<UInt32>, _ x: Int, _ y: Int, _ clip: [Rect], _ fb: Framebuffer) {
        for r in clip {
            let x0 = max(x, r.x), y0 = max(y, r.y), x1 = min(x + 64, r.x + r.w, fb.width), y1 = min(y + 64, r.y + r.h, fb.height)
            guard x0 < x1 else { continue }
            var j = y0; while j < y1 { memcpy(fb.px + j * fb.width + x0, px + (j - y) * 64 + x0 - x, (x1 - x0) * 4); j += 1 }
        }
    }
    /// `n` pieces of work over the processors, all but one: main needs that. A worker takes the next few when it is done,
    /// so that a slow core never holds up the rest; each worker has its own room.
    static func each(_ n: Int, _ f: (Int, Room) -> Void) {
        let few = 4, workers = min((n + few - 1) / few, ProcessInfo.processInfo.activeProcessorCount - 1)
        if workers < 2 || n < 6 { let r = Room(); defer { r.free() }; for i in 0..<n { f(i, r) }; return }
        withoutActuallyEscaping(f) { f in
            let g = Work(f, n)
            DispatchQueue.concurrentPerform(iterations: workers) { _ in let r = Room(); defer { r.free() }; while let part = g.take(few) { for i in part { g.f(i, r) } } }
        }
    }
    private final class Work: @unchecked Sendable {
        let f: (Int, Room) -> Void, n: Int; private let lock = NSLock(); private var next = 0
        init(_ f: @escaping (Int, Room) -> Void, _ n: Int) { self.f = f; self.n = n }
        func take(_ k: Int) -> Range<Int>? { lock.lock(); defer { lock.unlock() }; guard next < n else { return nil }; let a = next; next = min(n, a + k); return a..<next }
    }
}

/// The tiles of one surface, as the progressive form keeps them between messages.
final class ProgressiveSurface {
    final class Tile {
        /// Quantized coefficients of Y, Cb, Cr; the next frame may be a difference to them.
        let q = UnsafeMutablePointer<Int16>.allocate(capacity: 4096 * 3)
        /// Signs so far, only while bits are still missing.
        var signs: UnsafeMutablePointer<Int8>?
        var missing = [RemoteFX.Shifts](repeating: [UInt8](repeating: 0, count: 10), count: 3), shifts: [RemoteFX.Shifts] = [], extrapolated = false, frame = -1
        init() { q.initialize(repeating: 0, count: 4096 * 3) }
        deinit { q.deallocate(); signs?.deallocate() }
        func remember() { if signs == nil { signs = .allocate(capacity: 4096 * 3) } }
        func forget() { signs?.deallocate(); signs = nil }
    }
    private var tiles: [Tile?], across: Int, down: Int, frame = 0, drawn: [Int] = []
    init(width: Int, height: Int) { across = (width + 63) / 64; down = (height + 63) / 64; tiles = Array(repeating: nil, count: across * down) }
    /// Regions of one frame may show tiles that an earlier region of it brought.
    func newFrame() { frame += 1; drawn.removeAll(keepingCapacity: true) }

    private struct Job { let tile: Tile, index, kind: Int, difference: Bool, shifts: [RemoteFX.Shifts], quality: [RemoteFX.Shifts], data: [In] }

    func decode(_ d: inout In, into fb: Framebuffer, dirty: inout Dirty, stop: () -> Bool) throws {
        while d.left >= 6 {
            let type = try d.le16(), n = try d.le32(); var b = try d.sub(n - 6)
            if type == 0xCCC4 { try region(&b, fb, &dirty, stop) }                      // sync, context and frame marks say nothing we need
            if stop() { return }
        }
    }

    private func region(_ d: inout In, _ fb: Framebuffer, _ dirty: inout Dirty, _ stop: () -> Bool) throws {
        guard try d.u8() == 64 else { throw RDPError("progressive: tile size") }
        let nr = try d.le16(), nq = try d.u8(), np = try d.u8(), extrapolated = try d.u8() & 1 != 0, nt = try d.le16(); try d.skip(4)
        guard nr <= RemoteFX.mostRects else { throw RDPError("progressive: rectangles") }
        var clip: [Rect] = []
        for _ in 0..<nr {
            let x = try d.le16(), y = try d.le16(), w = try d.le16(), h = try d.le16()
            let r = Rect(x, y, min(w, fb.width - x), min(h, fb.height - y)); if r.w > 0, r.h > 0 { clip.append(r); dirty.add(r) }
        }
        var quant: [RemoteFX.Shifts] = [], quality: [[RemoteFX.Shifts]] = []
        for _ in 0..<nq { quant.append(try RemoteFX.shifts(&d, swapped: false)) }
        for _ in 0..<np { try d.skip(1); var q: [RemoteFX.Shifts] = []; for _ in 0..<3 { q.append(try RemoteFX.shifts(&d, swapped: false)) }; quality.append(q) }
        let whole = [RemoteFX.Shifts](repeating: [UInt8](repeating: 0, count: 10), count: 3), bands = extrapolated ? RemoteFX.extrapolated : RemoteFX.plain

        var jobs: [Job] = [], seen = Set<Int>(), mine = Set<Int>()
        func flush() {
            guard !jobs.isEmpty else { return }
            let work = jobs, c = clip
            RemoteFX.each(work.count) { i, room in
                let j = work[i]; ProgressiveSurface.run(j, bands, room); RemoteFX.paint(j.tile.q, j.tile.shifts, bands, room)
                RemoteFX.blit(room.px, j.index % across * 64, j.index / across * 64, c, fb)
            }
            jobs.removeAll(keepingCapacity: true); seen.removeAll(keepingCapacity: true)
        }
        for _ in 0..<nt {
            let type = try d.le16(), n = try d.le32(); var b = try d.sub(n - 6)
            guard (0xCCC5...0xCCC7).contains(type) else { throw RDPError("progressive: tile kind") }
            let qi = [try b.u8(), try b.u8(), try b.u8()], x = try b.le16(), y = try b.le16()
            guard x < across, y < down, qi.allSatisfy({ $0 < nq }) else { throw RDPError("progressive: tile") }
            let i = y * across + x; var difference = false, q = whole
            if type != 0xCCC7 { difference = try b.u8() & 1 != 0 }
            if type != 0xCCC5 { let k = try b.u8(); if k != 255 { guard k < np else { throw RDPError("progressive: quality") }; q = quality[k] } }
            var sizes: [Int] = []; for _ in 0..<(type == 0xCCC7 ? 6 : 4) { sizes.append(try b.le16()) }
            var data: [In] = []; for s in sizes { data.append(try b.sub(s)) }
            // The same tile twice in one region: the second waits for the first.
            if !seen.insert(i).inserted { flush(); if stop() { return }; seen.insert(i) }
            mine.insert(i)
            if tiles[i] == nil { tiles[i] = Tile() }
            let t = tiles[i]!
            if type == 0xCCC7, t.shifts.isEmpty { throw RDPError("progressive: nothing to improve") }
            t.shifts = qi.map { quant[$0] }; t.extrapolated = extrapolated
            if t.frame != frame { t.frame = frame; drawn.append(i) }
            jobs.append(Job(tile: t, index: i, kind: type, difference: difference, shifts: t.shifts, quality: q, data: data))
            if jobs.count >= 256 { flush(); if stop() { return } }
        }
        flush()
        // Rectangles over tiles that came with an earlier region of this frame.
        guard mine.count < drawn.count, !stop() else { return }
        let rest = drawn.filter { i in !mine.contains(i) && clip.contains { r in r.x < (i % across + 1) * 64 && r.x + r.w > i % across * 64 && r.y < (i / across + 1) * 64 && r.y + r.h > i / across * 64 } }
        let c = clip
        RemoteFX.each(rest.count) { k, room in
            let i = rest[k], t = tiles[i]!
            RemoteFX.paint(t.q, t.shifts, t.extrapolated ? RemoteFX.extrapolated : RemoteFX.plain, room); RemoteFX.blit(room.px, i % across * 64, i / across * 64, c, fb)
        }
    }

    private static func run(_ j: Job, _ bands: [RemoteFX.Band], _ room: RemoteFX.Room) {
        let t = j.tile
        if j.kind == 0xCCC7 { for k in 0..<3 { upgrade(t, k, j.quality[k], j.data[2 * k], j.data[2 * k + 1], bands) } }
        else {
            if !j.difference { t.q.update(repeating: 0, count: 4096 * 3) }
            let rough = j.quality.contains { $0.contains { $0 != 0 } }
            if rough { t.remember() } else { t.forget() }
            for k in 0..<3 { first(t, k, j.quality[k], j.data[k], bands, room.c) }
        }
        if j.kind == 0xCCC7, !t.missing.contains(where: { $0.contains { $0 != 0 } }) { t.forget() }
    }

    /// The first pass (3.3.8.2.1.1), or all of a tile at once; `c` = room for its coefficients.
    static func first(_ t: Tile, _ k: Int, _ now: RemoteFX.Shifts, _ d: In, _ bands: [RemoteFX.Band], _ c: UnsafeMutablePointer<Int16>) {
        let q = t.q + k * 4096, ll = bands[bands.count - 1], n = ll.at + ll.w * ll.h
        d.b.withUnsafeBufferPointer { RemoteFX.rlgr($0.baseAddress! + d.at, d.left, three: false, c, n) }
        for i in (ll.at + 1)..<n { c[i] = c[i] &+ c[i - 1] }
        if let s = t.signs { for i in 0..<n { s[k * 4096 + i] = c[i] > 0 ? 1 : c[i] < 0 ? -1 : 0 } }
        for (i, b) in bands.enumerated() { let s = Int16(now[i]); for x in b.at..<(b.at + b.w * b.h) { q[x] = q[x] &+ c[x] &<< s } }
        t.missing[k] = now
    }

    /// The next bits of every coefficient (3.3.8.2.1.2): raw where the sign is known, run-length coded where it was zero.
    static func upgrade(_ t: Tile, _ k: Int, _ now: RemoteFX.Shifts, _ a: In, _ b: In, _ bands: [RemoteFX.Band]) {
        guard let signs = t.signs else { return }
        let q = t.q + k * 4096, sign = signs + k * 4096
        a.b.withUnsafeBufferPointer { p in b.b.withUnsafeBufferPointer { r in
            var srl = RemoteFX.Bits(p.baseAddress! + a.at, a.left), raw = RemoteFX.Bits(r.baseAddress! + b.at, b.left), kp = 8, zeros = 0, value = false
            @inline(__always) func next(_ n: Int) -> Int16 {
                while true {
                    if zeros > 0 { zeros -= 1; return 0 }
                    if value {
                        value = false; let minus = srl.get(1) != 0; var m: Int16 = 1
                        let top = Int16(truncatingIfNeeded: (1 << n) - 1); while m < top, srl.get(1) == 0 { m += 1 }
                        return minus ? -m : m
                    }
                    if srl.get(1) == 0 { zeros = 1 << (kp >> 3); kp = min(80, kp + 4) } else { zeros = Int(srl.get(kp >> 3)); kp = max(0, kp - 6); value = true }
                }
            }
            for (i, band) in bands.enumerated() {
                let n = Int(t.missing[k][i]) - Int(now[i]), s = Int16(now[i]); guard n > 0 else { continue }
                t.missing[k][i] = now[i]
                for x in band.at..<(band.at + band.w * band.h) {
                    if i == bands.count - 1 { q[x] = q[x] &+ Int16(truncatingIfNeeded: raw.get(n)) &<< s }
                    else if sign[x] > 0 { q[x] = q[x] &+ Int16(truncatingIfNeeded: raw.get(n)) &<< s }
                    else if sign[x] < 0 { q[x] = q[x] &- Int16(truncatingIfNeeded: raw.get(n)) &<< s }
                    else { let v = next(n); if v != 0 { q[x] = q[x] &+ v &<< s; sign[x] = v > 0 ? 1 : -1 } }
                }
            }
        } }
    }
}

/// Plain RemoteFX inside the graphics pipeline (codec 3): no state but the entropy coder's kind.
enum PlainRemoteFX {
    static func decode(_ d: inout In, at o: Rect, into fb: Framebuffer, stop: () -> Bool = { false }) throws {
        var clip: [Rect] = []
        while d.left >= 6 {
            let type = try d.le16(), n = try d.le32(); var b = try d.sub(n - 6)
            if type == 0xCCC6 {
                try b.skip(3); clip = []; let nr = try b.le16(); guard nr <= RemoteFX.mostRects else { throw RDPError("RemoteFX: rectangles") }
                for _ in 0..<nr { let x = try b.le16(), y = try b.le16(), w = try b.le16(), h = try b.le16(); clip.append(Rect(o.x + x, o.y + y, min(w, o.w - x), min(h, o.h - y))) }
                if clip.isEmpty { clip = [o] }
            } else if type == 0xCCC7 {
                try b.skip(6); let three = try b.le16() >> 10 & 15 == 4, nq = try b.u8(); try b.skip(1); let nt = try b.le16(); try b.skip(4)
                var quant: [RemoteFX.Shifts] = []; for _ in 0..<nq { quant.append(try RemoteFX.shifts(&b, swapped: true)) }
                var jobs: [(Int, Int, [Int], [In])] = [], seen = Set<Int>()
                func flush() {
                    let work = jobs, c = clip
                    RemoteFX.each(work.count) { i, room in
                        let q = UnsafeMutablePointer<Int16>.allocate(capacity: 4096 * 3); defer { q.deallocate() }
                        for k in 0..<3 {
                            let p = q + k * 4096, s = work[i].3[k]; s.b.withUnsafeBufferPointer { RemoteFX.rlgr($0.baseAddress! + s.at, s.left, three: three, p, 4096) }
                            for i in 4033..<4096 { p[i] = p[i] &+ p[i - 1] }
                        }
                        RemoteFX.paint(q, work[i].2.map { quant[$0] }, RemoteFX.plain, room); RemoteFX.blit(room.px, o.x + work[i].0 * 64, o.y + work[i].1 * 64, c, fb)
                    }
                    jobs = []; seen = []
                }
                for _ in 0..<nt {
                    guard try b.le16() == 0xCAC3 else { throw RDPError("RemoteFX: tile") }
                    var t = try b.sub(try b.le32() - 6)
                    let qi = [try t.u8(), try t.u8(), try t.u8()], x = try t.le16(), y = try t.le16(), sizes = [try t.le16(), try t.le16(), try t.le16()]
                    guard qi.allSatisfy({ $0 < nq }), x * 64 < o.w, y * 64 < o.h else { throw RDPError("RemoteFX: tile") }
                    if !seen.insert(y << 16 | x).inserted { flush(); if stop() { return }; seen.insert(y << 16 | x) }
                    var data: [In] = []; for s in sizes { data.append(try t.sub(s)) }; jobs.append((x, y, qi, data))
                    if jobs.count >= 256 { flush(); if stop() { return } }
                }
                flush()
            }
        }
    }
}
