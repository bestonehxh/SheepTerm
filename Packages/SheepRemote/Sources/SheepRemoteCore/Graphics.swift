import Foundation

/// The graphics pipeline (MS-RDPEGFX), client side: surfaces the server draws on, a bitmap cache, and frames that reach
/// the screen whole. sans I/O: `receive` a message of the channel, then send what `out` holds.
final class Graphics {
    /// A new screen size; the closure swaps the framebuffer.
    var onReset: ((Int, Int) -> Void)?
    /// A frame is complete: copy these parts of a surface to the screen at (`x`, `y`).
    var onPresent: ((Framebuffer, Dirty, Int, Int) -> Void)?, onFrame: (() -> Void)?
    var stop: () -> Bool = { false }
    private(set) var out: [[UInt8]] = [], codecs: [String: Int] = [:], frames = 0, resets = 0

    private final class Surface {
        let fb: Framebuffer; var dirty = Dirty(), painted = false, whole = false, order = 0, origin: (Int, Int)?, tiles: ProgressiveSurface?
        init(_ w: Int, _ h: Int) { fb = Framebuffer(width: w, height: h) }
        func add(_ r: Rect) { dirty.add(r); painted = true }
        /// What it takes in memory: tiles are whole ones.
        static func area(_ w: Int, _ h: Int) -> Int { ((w + 63) & ~63) * ((h + 63) & ~63) }
    }
    private var surfaces: [Int: Surface] = [:], cache: [Int: (w: Int, h: Int, px: [UInt32])] = [:], cached = 0, area = 0
    private let zgfx = Zgfx(), clear = ClearCodec()
    private var scratch: [UInt8] = [], inFrame = false, mapped = 0
    /// Bytes one message may hold: a whole 5K screen without compression.
    static let most = 64 << 20

    /// The channel is open: what we can decode. The 16 MB cache, and no H.264.
    init() {
        var o = Out(); o.le16(3); for (v, f) in [(0x0008_0004, 2), (0x0008_0105, 2), (0x000A_0002, 0x22)] { o.le32(v); o.le32(4); o.le32(f) }
        reply(0x12, o.b)
    }
    func takeOutput() -> [[UInt8]] { defer { out = [] }; return out }
    private func reply(_ cmd: Int, _ body: [UInt8]) { var o = Out(); o.le16(cmd); o.le16(0); o.le32(body.count + 8); out.append(o.b + body) }

    func receive(_ m: In) throws {
        var m = m; let bytes = try zgfx.decompress(&m, limit: Graphics.most); guard !bytes.isEmpty else { return }
        var d = In(bytes)
        while d.left > 0 {
            let cmd = try d.le16(); try d.skip(2); let n = try d.le32(); guard n >= 8 else { throw RDPError("graphics: length") }
            var b = try d.sub(n - 8); if stop() { return }
            try command(cmd, &b)
        }
        if !inFrame { present() }
    }
    private func surface(_ id: Int) throws -> Surface { guard let s = surfaces[id] else { throw RDPError("graphics: unknown surface") }; return s }
    private func rect(_ d: inout In, _ s: Surface) throws -> Rect {
        let l = try d.le16(), t = try d.le16(), r = try d.le16(), b = try d.le16()
        guard r >= l, b >= t, r <= s.fb.width, b <= s.fb.height else { throw RDPError("graphics: outside the surface") }
        return Rect(l, t, r - l, b - t)
    }

    private func command(_ cmd: Int, _ d: inout In) throws {
        switch cmd {
        case 1:                                                             // a picture
            let s = try surface(try d.le16()), codec = try d.le16(); try d.skip(1); let r = try rect(&d, s); var b = try d.sub(try d.le32())
            guard r.area > 0 else { return }
            switch codec {
            case 0:
                count("raw"); try b.need(r.area * 4)
                b.b.withUnsafeBytes { p in for y in 0..<r.h { let o = s.fb.px + (r.y + y) * s.fb.width + r.x; memcpy(o, p.baseAddress! + b.at + y * r.w * 4, r.w * 4); for x in 0..<r.w { o[x] |= 0xFF00_0000 } } }
            case 3: count("remotefx"); try PlainRemoteFX.decode(&b, at: r, into: s.fb, stop: stop)
            case 8: count("clear"); try clear.decode(&b, r, into: s.fb, stop: stop)
            case 10: count("planar"); try Planar.decode(b.b, b.at, b.end, w: r.w, h: r.h, visible: r, down: true, into: s.fb, scratch: &scratch)
            case 12: return                                                 // transparency of a surface: the screen has none
            default: throw RDPError("graphics: codec \(codec) was not agreed")
            }
            s.add(r)
        case 2:                                                             // progressive
            let s = try surface(try d.le16()); guard try d.le16() == 9 else { throw RDPError("graphics: codec") }
            try d.skip(5); var b = try d.sub(try d.le32()); count("progressive")
            if s.tiles == nil { s.tiles = ProgressiveSurface(width: s.fb.width, height: s.fb.height) }
            if !inFrame { s.tiles!.newFrame() }
            try s.tiles!.decode(&b, into: s.fb, dirty: &s.dirty, stop: stop); if !s.dirty.isEmpty { s.painted = true }
        case 3: break                                                       // the coefficients stay: the next frame may build on them
        case 4:
            let s = try surface(try d.le16()), c = 0xFF00_0000 | UInt32(truncatingIfNeeded: try d.le32())
            for _ in 0..<(try d.le16()) { let r = try rect(&d, s); s.fb.fill(r.x, r.y, r.w, r.h, c); s.add(r); if stop() { return } }
        case 5:
            let a = try surface(try d.le16()), s = try surface(try d.le16()), r = try rect(&d, a)
            for _ in 0..<(try d.le16()) {
                let to = Rect(try d.le16(), try d.le16(), r.w, r.h); try fits(to, s); if stop() { return }
                if a === s { s.fb.move(from: r.x, r.y, to: to) } else { copy(a.fb, r, s.fb, to.x, to.y) }; s.add(to)
            }
        case 6:
            let s = try surface(try d.le16()); try d.skip(8); let slot = try d.le16(), r = try rect(&d, s)
            evict(slot); cached += r.area; guard cached <= 5 << 20 else { throw RDPError("graphics: cache") }        // 16 MB, and some
            var px: [UInt32] = []; px.reserveCapacity(r.area)
            for y in 0..<r.h { px.append(contentsOf: UnsafeBufferPointer(start: s.fb.px + (r.y + y) * s.fb.width + r.x, count: r.w)) }
            cache[slot] = (r.w, r.h, px)
        case 7:
            let slot = try d.le16(), s = try surface(try d.le16()); guard let c = cache[slot] else { throw RDPError("graphics: empty cache slot") }
            for _ in 0..<(try d.le16()) {
                let to = Rect(try d.le16(), try d.le16(), c.w, c.h); try fits(to, s); if stop() { return }
                c.px.withUnsafeBufferPointer { p in for y in 0..<c.h where c.w > 0 { memcpy(s.fb.px + (to.y + y) * s.fb.width + to.x, p.baseAddress! + y * c.w, c.w * 4) } }
                s.add(to)
            }
        case 8: evict(try d.le16())
        case 9:
            let id = try d.le16(), w = try d.le16(), h = try d.le16(); drop(id)
            guard w > 0, h > 0, surfaces.count < 1024, area + Surface.area(w, h) <= 7680 * 4320 * 2 else { throw RDPError("graphics: surface size") }
            area += Surface.area(w, h); surfaces[id] = Surface(w, h)
        case 10: drop(try d.le16())
        case 11: inFrame = true; for s in surfaces.values { s.tiles?.newFrame() }
        case 12:
            let id = try d.le32(); inFrame = false; present(); frames += 1
            var o = Out(); o.le32(0); o.le32(id); o.le32(frames); reply(0x0D, o.b)
        case 14:
            let w = try d.le32(), h = try d.le32(); guard w > 0, h > 0, w <= 32766, h <= 32766, w * h <= 7680 * 4320 else { throw RDPError("graphics: screen size") }
            resets += 1; onReset?(w, h); for s in surfaces.values { s.whole = true }
        case 15, 0x17:                                                      // where a surface goes; scaled only for other kinds of client
            let s = try surface(try d.le16()); try d.skip(2); s.origin = (try d.le32(), try d.le32()); s.dirty.clear(); mapped += 1; s.order = mapped
            s.whole = true                                                  // from its first picture on: an empty one would only black out what is there
        default: break                                                      // confirmed capabilities, windows of single programs
        }
    }
    private func count(_ s: String) { codecs[s, default: 0] += 1 }
    private func fits(_ r: Rect, _ s: Surface) throws { guard r.x + r.w <= s.fb.width, r.y + r.h <= s.fb.height else { throw RDPError("graphics: outside the surface") } }
    private func copy(_ a: Framebuffer, _ r: Rect, _ b: Framebuffer, _ x: Int, _ y: Int) { for j in 0..<r.h { memcpy(b.px + (y + j) * b.width + x, a.px + (r.y + j) * a.width + r.x, r.w * 4) } }
    private func evict(_ slot: Int) { if let c = cache.removeValue(forKey: slot) { cached -= c.w * c.h } }
    private func drop(_ id: Int) { if let s = surfaces.removeValue(forKey: id) { area -= Surface.area(s.fb.width, s.fb.height) } }
    /// The screen got another size outside the pipeline: what the surfaces hold is shown again.
    func showAll() { for s in surfaces.values { s.whole = true }; if !inFrame { present() } }
    private func present() {
        var any = false
        for s in surfaces.values.sorted(by: { $0.order < $1.order }) {       // the last one mapped is on top
            if s.whole, s.painted, s.origin != nil { s.whole = false; s.dirty.add(Rect(0, 0, s.fb.width, s.fb.height)) }
            if !s.dirty.isEmpty, let o = s.origin { onPresent?(s.fb, s.dirty, o.0, o.1); any = true }; s.dirty.clear()
        }
        if any { onFrame?() }
    }
}

/// Dynamic channels over the static one (MS-RDPEDYC), version 2: messages are never compressed here.
struct DynamicChannels {
    /// A class: a message grows in place, piece by piece.
    private final class Channel { let name: String; var message: [UInt8] = [], total = 0; init(_ n: String) { name = n } }
    private var open: [Int: Channel] = [:]
    enum Event { case opened(Int, String), closed(Int, String), message(Int, String, In) }
    /// Names we take; anything else is turned down.
    static let graphics = "Microsoft::Windows::RDS::Graphics", display = "Microsoft::Windows::RDS::DisplayControl"

    mutating func receive(_ d: inout In, takes: (String) -> Bool, send: ([UInt8]) -> Void) throws -> Event? {
        let head = try d.u8(), size = head & 3
        func number(_ k: Int, _ d: inout In) throws -> Int { switch k { case 0: try d.u8(); case 1: try d.le16(); case 2: try d.le32(); default: throw RDPError("channel: number") } }
        switch head >> 4 {
        case 5: try d.skip(1); let v = try d.le16(); send([0x50, 0, UInt8(min(v, 2)), 0]); return nil
        case 1:
            let id = try number(size, &d); var n: [UInt8] = []; while d.left > 0 { let c = UInt8(try d.u8()); if c == 0 { break }; n.append(c) }
            let name = String(decoding: n, as: UTF8.self), ok = takes(name)
            var o = Out([UInt8(0x10 | size)]); if size == 0 { o.u8(id) } else if size == 1 { o.le16(id) } else { o.le32(id) }
            o.le32(ok ? 0 : 0x8000_4005); send(o.b); guard ok else { return nil }
            guard open.count < 8 || open[id] != nil else { throw RDPError("channel: too many") }
            open[id] = Channel(name); return .opened(id, name)
        case 2:
            let id = try number(size, &d), total = try number(head >> 2 & 3, &d); guard let c = open[id] else { return nil }
            guard total <= (c.name == DynamicChannels.graphics ? Graphics.most : 1 << 16), d.left <= total else { throw RDPError("channel: length") }
            if d.left == total { c.total = 0; c.message = []; return .message(id, c.name, d) }
            var m = [UInt8](); m.reserveCapacity(min(total, 1 << 20)); m += try d.take(d.left); c.message = m; c.total = total; return nil
        case 3:
            let id = try number(size, &d); guard let c = open[id] else { return nil }
            if c.total == 0 { return .message(id, c.name, d) }
            c.message.append(contentsOf: d.b[d.at..<d.end]); let have = c.message.count
            guard have <= c.total else { throw RDPError("channel: length") }; guard have == c.total else { return nil }
            let m = c.message; c.message = []; c.total = 0; return .message(id, c.name, In(m))
        case 4: let id = try number(size, &d); guard let c = open.removeValue(forKey: id) else { return nil }; send([UInt8(0x40 | size)] + d.b[(d.at - (size == 0 ? 1 : size == 1 ? 2 : 4))..<d.at]); return .closed(id, c.name)
        default: return nil
        }
    }
    /// One message of ours in as many pieces as it takes.
    static func pack(_ id: Int, _ m: [UInt8]) -> [[UInt8]] {
        let k = id < 256 ? 0 : id < 65536 ? 1 : 2
        func head(_ cmd: Int) -> Out { var o = Out([UInt8(cmd << 4 | k)]); if k == 0 { o.u8(id) } else if k == 1 { o.le16(id) } else { o.le32(id) }; return o }
        if m.count <= 1590 { return [head(3).b + m] }
        var o = head(2); o.b[0] |= 2 << 2; o.le32(m.count); var r = [o.b + m[..<1500]]
        for i in stride(from: 1500, to: m.count, by: 1500) { r.append(head(3).b + m[i..<min(i + 1500, m.count)]) }; return r
    }
}
