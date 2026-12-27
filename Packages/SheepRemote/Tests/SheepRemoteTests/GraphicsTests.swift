import XCTest
@testable import SheepRemote
@testable import SheepRemoteCore

/// The decoders against the worked examples of Microsoft's documents, and the pipeline against a small server of our own.
final class GraphicsTests: XCTestCase {
    func hex(_ s: String) -> [UInt8] { let h = s.filter { !$0.isWhitespace }; return stride(from: 0, to: h.count, by: 2).map { let i = h.index(h.startIndex, offsetBy: $0); return UInt8(h[i..<h.index(i, offsetBy: 2)], radix: 16)! } }
    func unpack(_ s: String, _ z: Zgfx = Zgfx()) throws -> [UInt8] { var d = In(hex(s)); return try z.decompress(&d, limit: 1 << 20) }

    // MARK: bulk compression (MS-RDPEGFX 4.2.1.1)
    func testBulkExamples() throws {
        XCTAssertEqual(try unpack("E024CE9B19621800"), [1, 2, 255, 0x65, 0x65, 0x65, 0x65, 0x65])
        XCTAssertEqual(try unpack("E004 54686520"), Array("The ".utf8))
        XCTAssertEqual(try unpack("E02420908871 1FB201"), Array(String(repeating: "ABC", count: 20).utf8))
        // A raw run inside a compressed segment, then the bit stream goes on.
        XCTAssertEqual(try unpack("E024 88000180 414243 2080 07"), Array("ABCA".utf8))
    }
    func testBulkHistoryAndLimits() throws {
        let z = Zgfx(); XCTAssertEqual(try unpack("E004 414243", z), [65, 66, 67])
        // distance 3, length 3, out of the segment before; then two segments in one message
        XCTAssertEqual(try unpack("E024 88C0 05", z), [65, 66, 67])
        XCTAssertEqual(try unpack("E1 0200 06000000 04000000 04414243 04000000 04444546", z), Array("ABCDEF".utf8))
        for bad in ["", "E2", "E0", "E005", "E024", "E1 0100 FFFFFFFF 01000000 04", "E1 0100 09000000 02000000 0441", "E1 0100 01000000 FFFFFFFF 04", "E024 BE000000 00", "E024 89FFFFFFFFFF 00", "E024 8BFFFF 00"] { XCTAssertThrowsError(try unpack(bad), bad) }
        XCTAssertEqual(try unpack("E1 0200 01000000 01000000 04 02000000 0441"), [65])
    }

    // MARK: ClearCodec (4.1.1)
    func clear(_ c: ClearCodec, _ s: String, _ w: Int, _ h: Int) throws -> [UInt32] {
        let fb = Framebuffer(width: w + 2, height: h + 2); var d = In(hex(s)); try c.decode(&d, Rect(1, 1, w, h), into: fb)
        for x in 0..<(w + 2) { XCTAssertEqual(fb.px[x], 0xFF00_0000); XCTAssertEqual(fb.px[(h + 1) * (w + 2) + x], 0xFF00_0000) }
        return (0..<(w * h)).map { fb.px[($0 / w + 1) * (w + 2) + 1 + $0 % w] & 0xFF_FFFF }
    }
    static let rlex = """
    000d000000000000000082000000 000000004e001100750000 00020effffff000000dbffff003a90ffb66666b6ffb66600 90dbff00003adb903a3a90db660000ffffb6646464110411
    4c114c114c114c114c00471300010104000100004716001102004729001101004 90a000100040001000 04a0a00090001000047050001011c0001 00114c114c114c00470d4d004d
    """
    func testClearCodecExamples() throws {
        let c = ClearCodec(), p = try clear(c, Self.rlex, 78, 17)
        XCTAssertEqual(p[0], 0xFFFFFF); XCTAssertEqual(Set(p).count, 14, "every colour of the palette is used"); XCTAssertEqual(p.last, 0xFFFFFF)
        // Residual runs with the long form of a length.
        let r = try clear(c, "00df0e0000000000000000000000 fefefeff8005ffffff40fefefe40", 64, 24)
        XCTAssertEqual(r[1407], 0xFEFEFE); XCTAssertEqual(r[1408], 0xFFFFFF); XCTAssertEqual(r[1471], 0xFFFFFF); XCTAssertEqual(r[1472], 0xFEFEFE)
    }
    func testClearCodecBarsAndGlyphs() throws {
        let c = ClearCodec()
        // 3 columns of 2: a short bar given (blue below grey), the bar cache, the short cache one lower.
        let head = "0100 0500 00000000", band = "0000 0200 0000 0100 0A0B0C 0001 FF0000 0080 0040 01"
        let first = try clear(c, head + "18000000 00000000".replacingOccurrences(of: "18", with: String(format: "%02x", hex(band).count)) + band, 3, 2)
        XCTAssertEqual(first, [0x0000FF, 0x0000FF, 0x0C0B0A, 0x0C0B0A, 0x0C0B0A, 0x0000FF])
        XCTAssertEqual(try clear(c, "0301 0500", 3, 2), first, "the glyph comes back"); XCTAssertEqual(try clear(c, "0301 0500", 2, 3), first, "in any shape of that area")
        for (bad, w, h) in [("0301 0600", 3, 2), ("0200", 3, 2), ("0100 A00F", 3, 2), ("0100 0500", 64, 32), ("0000 04000000 00000000 00000000 FFFFFF07", 3, 2), ("0000 00000000 0D000000 00000000 0000 0300 0000 0100 000000 0080", 3, 2),
                            ("0000 00000000 0D000000 00000000 0000 0000 0000 0100 000000 0003", 3, 2), ("0000 00000000 00000000 0E000000 0100 0000 0300 0100 01000000 02 01", 3, 2),
                            ("0000 00000000 00000000 13000000 0000 0000 0300 0200 06000000 02 01 FFFFFF 01 00", 3, 2), ("0000 FFFFFFFF 00000000 00000000", 3, 2)] {
            XCTAssertThrowsError(try clear(ClearCodec(), bad, w, h), bad)
        }
    }
    func testNSCodec() throws {
        // 6 x 1 without loss of size: luma as a run (value twice, length - 2, then the last four as they are), flat chroma raw.
        let red = "0000 00000000 00000000 2C000000 0000 0000 0600 0100".replacingOccurrences(of: "2C", with: String(format: "%02x", 13 + 20 + 6 + 6 + 6))
        let body = "06000000 06000000 06000000 00000000 01 00 0000" + "404040404040" + "7F7F7F7F7F7F" + "C1C1C1C1C1C1"
        let p = try clear(ClearCodec(), red + "26000000 01" + body, 6, 1); XCTAssertEqual(p, [UInt32](repeating: 0xFE0100, count: 6), "a full red")
        var o = [UInt8](repeating: 0, count: 10), d = In(hex("4141 03 42 43444546")); try NSCodec.plane(&d, 10, &o, 0); XCTAssertEqual(o, hex("4141414141 42 43444546"))
        for bad in ["4141 FF FFFFFFFF 43444546", "4141 07 43444546", "41", "4142434445"] { d = In(hex(bad)); XCTAssertThrowsError(try NSCodec.plane(&d, 10, &o, 0), bad) }
    }

    // MARK: RemoteFX (MS-RDPRFX 4.2.4, MS-RDPEGFX 4.1.2)
    func rlgr(_ s: String, _ n: Int) -> [Int16] { var o = [Int16](repeating: 9, count: n); let b = hex(s); b.withUnsafeBufferPointer { RemoteFX.rlgr($0.baseAddress!, b.count, three: false, &o, n) }; return o }
    func testProgressiveExamples() {
        XCTAssertEqual(rlgr("A8626DFFF700", 14), [-2, 0, 0, 0, 0, 0, 0, 0, 0, 1, 3, 1, -7, 6])
        let bands = [RemoteFX.Band(at: 0, w: 5, h: 1), .init(at: 5, w: 5, h: 1), .init(at: 10, w: 4, h: 1)], t = ProgressiveSurface.Tile(), c = UnsafeMutablePointer<Int16>.allocate(capacity: 4096); defer { c.deallocate() }
        func now() -> [Int16] { (0..<14).map { t.q[$0] } }
        t.remember(); t.missing[0] = [4, 3, 2]
        ProgressiveSurface.first(t, 0, [4, 3, 2], In(hex("A8626DFFF700")), bands, c); XCTAssertEqual(now(), [-32, 0, 0, 0, 0, 0, 0, 0, 0, 8, 12, 16, -12, 12])
        ProgressiveSurface.upgrade(t, 0, [0, 1, 2], In(hex("A0018000C949E000")), In(hex("20")), bands); XCTAssertEqual(now(), [-34, -13, 15, -3, 0, 0, -6, 4, -2, 8, 12, 16, -12, 12])
        ProgressiveSurface.first(t, 0, [4, 3, 2], In(hex("8876BDFFFEF2")), bands, c); XCTAssertEqual(now(), [-2, -13, 15, -3, 0, 0, -6, 4, -2, 8, 24, 12, 16, 4], "a difference tile")
        // The document lists the fifth value (+1) but leaves its two bits "01" out of the stream; they are in here.
        ProgressiveSurface.upgrade(t, 0, [0, 1, 2], In(hex("80070015 A70000")), In(hex("00")), bands); XCTAssertEqual(now(), [-2, -2, 3, -3, 1, 2, -6, 4, -2, 2, 24, 12, 16, 4])
        ProgressiveSurface.upgrade(t, 0, [0, 0, 0], In(hex("B000")), In(hex("C640")), bands); XCTAssertEqual(now(), [-2, -2, 3, -3, 1, 3, -7, 5, -2, 1, 24, 13, 18, 5], "frame 2 exactly")
    }
    /// The document's own 64 x 64 tile. It works in floating point, so a colour may differ by one step.
    func testRemoteFXExample() throws {
        let set = [UInt8](Data(base64Encoded: Self.tile)!), want = [UInt8](Data(base64Encoded: Self.picture)!)
        let fb = Framebuffer(width: 64, height: 64)
        var d = In([0xC6, 0xCC, 23, 0, 0, 0, 1, 0, 1, 1, 0, 0, 0, 0, 0, 64, 0, 64, 0, 0xC1, 0xCA, 1, 0] + set); try PlainRemoteFX.decode(&d, at: Rect(0, 0, 64, 64), into: fb)
        var worst = 0; for i in 0..<4096 { for c in 0..<3 { worst = max(worst, abs(Int(fb.px[i] >> UInt32(8 * c) & 255) - Int(want[i * 4 + c]))) } }
        XCTAssertLessThanOrEqual(worst, 1)
    }

    // MARK: the pipeline, played by a server of our own
    func le(_ v: Int, _ n: Int) -> [UInt8] { (0..<n).map { UInt8(v >> (8 * $0) & 255) } }
    func pdu(_ c: Int, _ b: [UInt8]) -> [UInt8] { le(c, 2) + le(0, 2) + le(b.count + 8, 4) + b }
    func rect(_ l: Int, _ t: Int, _ r: Int, _ b: Int) -> [UInt8] { le(l, 2) + le(t, 2) + le(r, 2) + le(b, 2) }
    func raw(_ m: [UInt8]) -> In { In([0xE0, 4] + m) }
    func testPipeline() throws {
        let g = Graphics(); XCTAssertEqual(g.takeOutput().first?.prefix(10), [0x12, 0, 0, 0, 46, 0, 0, 0, 3, 0][...])
        var shown: [(Rect, UInt32, Int, Int)] = [], sizes: [Int] = []; g.onReset = { sizes += [$0, $1] }
        g.onPresent = { f, d, x, y in for r in d.rects { shown.append((r, f.px[r.y * f.width + r.x], x, y)) } }
        try g.receive(raw(pdu(14, le(64, 4) + le(48, 4) + [UInt8](repeating: 0, count: 324)) + pdu(9, le(7, 2) + le(64, 2) + le(48, 2) + [0x20]) + pdu(15, le(7, 2) + le(0, 2) + le(3, 4) + le(4, 4))))
        XCTAssertEqual(sizes, [64, 48]); XCTAssertEqual(shown.count, 0, "nothing drawn yet"); shown = []
        let frame = pdu(11, le(0, 4) + le(9, 4)), end = pdu(12, le(9, 4))
        try g.receive(raw(frame + pdu(4, le(7, 2) + [1, 2, 3, 0] + le(1, 2) + rect(0, 0, 8, 8)))); XCTAssertTrue(shown.isEmpty, "half a frame is not shown")
        // cache it, put it elsewhere, copy that over itself
        try g.receive(raw(pdu(6, le(7, 2) + le(5, 8) + le(3, 2) + rect(0, 0, 8, 8)) + pdu(7, le(3, 2) + le(7, 2) + le(1, 2) + le(20, 2) + le(20, 2)) + pdu(5, le(7, 2) + le(7, 2) + rect(20, 20, 28, 28) + le(1, 2) + le(40, 2) + le(40, 2)) + end))
        XCTAssertEqual(shown.map(\.1), [0xFF030201, 0xFF030201, 0xFF030201]); XCTAssertEqual(shown.map { $0.0.x }, [0, 20, 40]); XCTAssertEqual(shown[0].2, 3)
        XCTAssertEqual(g.takeOutput(), [pdu(13, le(0, 4) + le(9, 4) + le(1, 4))]); shown = []
        // Raw and planar rows go top-down.
        try g.receive(raw(frame + pdu(1, le(7, 2) + le(0, 2) + [0x20] + rect(0, 0, 1, 2) + le(8, 4) + [1, 0, 0, 0, 2, 0, 0, 0]) + end)); XCTAssertEqual(shown.first?.1, 0xFF000001); shown = []
        try g.receive(raw(frame + pdu(1, le(7, 2) + le(10, 2) + [0x20] + rect(0, 0, 1, 2) + le(7, 4) + [0x20, 0, 0, 0, 0, 5, 6]) + end)); XCTAssertEqual(shown.first?.1, 0xFF000005)
        for bad in [pdu(4, le(8, 2) + le(0, 4) + le(0, 2)), pdu(4, le(7, 2) + le(0, 4) + le(1, 2) + rect(0, 0, 65, 1)), pdu(4, le(7, 2) + le(0, 4) + le(1, 2) + rect(5, 0, 4, 1)), pdu(7, le(9, 2) + le(7, 2) + le(0, 2)),
                    pdu(5, le(7, 2) + le(7, 2) + rect(0, 0, 8, 8) + le(1, 2) + le(60, 2) + le(0, 2)), pdu(7, le(3, 2) + le(7, 2) + le(1, 2) + le(60, 2) + le(0, 2)), pdu(9, le(1, 2) + le(65535, 2) + le(65535, 2) + [0x20]), pdu(14, le(0, 4) + le(0, 4)),
                    pdu(1, le(7, 2) + le(11, 2) + [0x20] + rect(0, 0, 8, 8) + le(0, 4)), pdu(1, le(7, 2) + le(0, 2) + [0x20] + rect(0, 0, 8, 8) + le(4, 4) + [0, 0, 0, 0]), [1, 0, 0, 0, 7, 0, 0, 0], [1, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF]] { XCTAssertThrowsError(try g.receive(raw(bad)), "\(bad.prefix(24))") }
        // A server that fills the cache without end is stopped.
        XCTAssertThrowsError(try { for slot in 0..<2000 { try g.receive(raw(pdu(6, le(7, 2) + le(0, 8) + le(slot, 2) + rect(0, 0, 64, 48)))) } }())
    }

    /// The run-length / Golomb-Rice encoder of MS-RDPRFX 3.1.8.1.7.3.2, first variant.
    func encode(_ v: [Int16]) -> [UInt8] {
        var out: [UInt8] = [], n = 0, k = 1, kp = 8, kr = 1, krp = 8
        func bit(_ b: Int) { if n % 8 == 0 { out.append(0) }; if b != 0 { out[n / 8] |= 0x80 >> UInt8(n % 8) }; n += 1 }
        func bits(_ x: Int, _ c: Int) { for i in stride(from: c - 1, through: 0, by: -1) { bit(x >> i & 1) } }
        func step(_ p: inout Int, _ d: Int) -> Int { p = min(80, max(0, p + d)); return p >> 3 }
        func golomb(_ m: Int) { let o = m >> kr; for _ in 0..<o { bit(1) }; bit(0); bits(m & ((1 << kr) - 1), kr); if o == 0 { kr = step(&krp, -2) } else if o != 1 { kr = step(&krp, o) } }
        var i = 0
        while i < v.count {
            if k > 0 {
                var z = 0; while i < v.count, v[i] == 0 { z += 1; i += 1 }
                while z >= 1 << k { bit(0); z -= 1 << k; k = step(&kp, 4) }
                if i == v.count { if z > 0 { bit(0) }; break }
                bit(1); bits(z, k); bit(v[i] < 0 ? 1 : 0); golomb(abs(Int(v[i])) - 1); i += 1; k = step(&kp, -6)
            } else { let x = Int(v[i]); i += 1; golomb(x < 0 ? -2 * x - 1 : 2 * x); k = step(&kp, x == 0 ? 3 : -3) }
        }
        return out + [0]
    }
    func testEntropyRoundTrip() {
        for round in 0..<40 {
            let v = (0..<4096).map { _ -> Int16 in Int.random(in: 0..<(1 + round % 9)) > 1 ? 0 : Int16.random(in: round % 3 == 0 ? -3...3 : round % 3 == 1 ? -300...300 : -4000...4000) }, b = encode(v)
            var o = [Int16](repeating: 0, count: 4096); b.withUnsafeBufferPointer { RemoteFX.rlgr($0.baseAddress!, b.count, three: false, &o, 4096) }; XCTAssertTrue(o == v, "round \(round)")
        }
        // Noise, short of data and all ones: no trap, no overrun.
        for n in [0, 1, 7, 300, 5000] { var b = (0..<n).map { _ in UInt8.random(in: 0...255) }; if n == 300 { b = [UInt8](repeating: 255, count: n) }; var o = [Int16](repeating: 0, count: 4097); o[4096] = 77; b.withUnsafeBufferPointer { p in for t in [false, true] { RemoteFX.rlgr(p.baseAddress ?? UnsafePointer(bitPattern: 1)!, n, three: t, &o, 4096) } }; XCTAssertEqual(o[4096], 77) }
    }

    /// A progressive message around the document's tile: `tiles` = (kind, x, y).
    func progressive(_ tiles: [(Int, Int, Int)], _ rects: [Rect]) -> [UInt8] {
        let t = [UInt8](Data(base64Encoded: Self.tile)!), at = 27, ny = Int(t[at + 13]) | Int(t[at + 14]) << 8, nb = Int(t[at + 15]) | Int(t[at + 16]) << 8, nr = Int(t[at + 17]) | Int(t[at + 18]) << 8
        // The same coefficients in the entropy code this format uses.
        var from = at + 19, parts: [[UInt8]] = []
        for n in [ny, nb, nr] { var c = [Int16](repeating: 0, count: 4096); t.withUnsafeBufferPointer { RemoteFX.rlgr($0.baseAddress! + from, n, three: true, &c, 4096) }; from += n; parts.append(encode(c)) }
        XCTAssertEqual(from, t.count); let data = parts.flatMap { $0 }, sizes = parts.flatMap { le($0.count, 2) }
        let body = tiles.flatMap { k, x, y in
            let b = k == 0xCCC5 ? [0, 0, 0] + le(x, 2) + le(y, 2) + [0] + sizes + le(0, 2) + data : k == 0xCCC6 ? [0, 0, 0] + le(x, 2) + le(y, 2) + [0, 255] + sizes + le(0, 2) + data : [0, 0, 0] + le(x, 2) + le(y, 2) + [255] + le(0, 12)
            return le(k, 2) + le(b.count + 6, 4) + b
        }
        // 66 66 77 88 98 of the document, with HL and LH in this format's order.
        let r = [64] + le(rects.count, 2) + [1, 0, 0] + le(tiles.count, 2) + le(body.count, 4) + rects.flatMap { le($0.x, 2) + le($0.y, 2) + le($0.w, 2) + le($0.h, 2) } + [0x66, 0x66, 0x77, 0x88, 0x98] + body
        return le(0xCCC0, 2) + le(12, 4) + le(0, 6) + le(0xCCC4, 2) + le(r.count + 6, 4) + r
    }
    func testProgressiveTiles() throws {
        let want = [UInt8](Data(base64Encoded: Self.picture)!), fb = Framebuffer(width: 200, height: 130), s = ProgressiveSurface(width: 200, height: 130); var dirty = Dirty()
        func near(_ x: Int, _ y: Int, _ tx: Int, _ ty: Int) -> Bool { (0..<3).allSatisfy { abs(Int(fb.px[(ty * 64 + y) * 200 + tx * 64 + x] >> UInt32(8 * $0) & 255) - Int(want[(y * 64 + x) * 4 + $0])) <= 1 } }
        s.newFrame(); var d = In(progressive([(0xCCC5, 0, 0), (0xCCC6, 1, 0)], [Rect(0, 0, 128, 10)])); try s.decode(&d, into: fb, dirty: &dirty) { false }
        XCTAssertTrue(near(3, 9, 0, 0)); XCTAssertTrue(near(40, 9, 1, 0)); XCTAssertEqual(fb.px[10 * 200 + 3], 0xFF00_0000, "outside the region")
        // A later region of the same frame shows more of a tile that came before.
        d = In(progressive([(0xCCC5, 2, 1)], [Rect(0, 10, 64, 54), Rect(128, 64, 72, 64)])); try s.decode(&d, into: fb, dirty: &dirty) { false }
        XCTAssertTrue(near(3, 40, 0, 0)); XCTAssertTrue(near(5, 5, 2, 1)); XCTAssertEqual(fb.px[40 * 200 + 70], 0xFF00_0000)
        // Many tiles go over several threads; the same one twice is taken in turn.
        d = In(progressive((0..<12).map { (0xCCC5, $0 % 4, $0 / 4 % 3) } + [(0xCCC5, 0, 0)], [Rect(0, 0, 200, 130)])); try s.decode(&d, into: fb, dirty: &dirty) { false }
        XCTAssertTrue((0..<8).allSatisfy { near(5, 60, $0 % 3, $0 / 4) || $0 / 4 == 2 }); XCTAssertTrue(near(7, 1, 3, 2))
        for bad in [[(0xCCC5, 4, 0)], [(0xCCC5, 0, 3)], [(0xCCC9, 0, 0)]] { d = In(progressive(bad, [Rect(0, 0, 9, 9)])); XCTAssertThrowsError(try s.decode(&d, into: fb, dirty: &dirty) { false }) }
        let fresh = ProgressiveSurface(width: 64, height: 64); d = In(progressive([(0xCCC7, 0, 0)], [Rect(0, 0, 9, 9)])); XCTAssertThrowsError(try fresh.decode(&d, into: fb, dirty: &dirty) { false }, "nothing to improve")
    }
    /// A whole 2880 x 1800 screen of one busy tile; a floor far above what an optimized build needs.
    func testProgressiveSpeed() throws {
        #if DEBUG
        throw XCTSkip("release only")
        #else
        let w = 2880, h = 1800, fb = Framebuffer(width: w, height: h), t = ProgressiveSurface(width: w, height: h), m = progressive((0..<(45 * 29)).map { (0xCCC5, $0 % 45, $0 / 45) }, [Rect(0, 0, w, h)])
        let t0 = Date(); for _ in 0..<10 { var d = In(m), dirty = Dirty(); t.newFrame(); try t.decode(&d, into: fb, dirty: &dirty) { false } }
        let ms = Date().timeIntervalSince(t0) * 100; print("speed: progressive 2880x1800, \(m.count / 1024) KB: \(String(format: "%.1f", ms)) ms"); XCTAssertLessThan(ms, 10_000, "also under a sanitizer on a busy machine")
        #endif
    }
    /// Both wavelets give a flat field back flat, and the edge handling holds for every band.
    func testInverseOfFlatAndNoise() {
        for bands in [RemoteFX.plain, RemoteFX.extrapolated] {
            XCTAssertEqual(bands[9].at + bands[9].w * bands[9].h, 4096)
            var c = [Int16](repeating: 0, count: 4096), o = [Int16](repeating: 1, count: 4096), t = [Int16](repeating: 0, count: 33 * 33 + 65 * 65)
            for i in bands[9].at..<4096 { c[i] = 320 }; RemoteFX.inverse(c, bands, &o, &t); XCTAssertEqual(Set(o), [320])
            // Extremes must not trap.
            for i in 0..<4096 { c[i] = i % 2 == 0 ? .max : .min }; RemoteFX.inverse(c, bands, &o, &t)
        }
    }
    func testDynamicChannels() throws {
        var c = DynamicChannels(), sent: [[UInt8]] = []
        func give(_ b: [UInt8]) throws -> DynamicChannels.Event? { var d = In(b); return try c.receive(&d, takes: { $0 != "AUDIO" }) { sent.append($0) } }
        _ = try give([0x50, 0, 3, 0] + le(0, 8)); XCTAssertEqual(sent, [[0x50, 0, 2, 0]]); sent = []
        _ = try give([0x10, 4] + Array("AUDIO\0".utf8)); XCTAssertEqual(sent, [[0x10, 4, 5, 0x40, 0, 0x80]]); sent = []
        guard case .opened(300, DynamicChannels.graphics)? = try give([0x11, 44, 1] + Array((DynamicChannels.graphics + "\0").utf8)) else { return XCTFail() }; XCTAssertEqual(sent, [[0x11, 44, 1, 0, 0, 0, 0]])
        XCTAssertNil(try give([0x25, 44, 1, 4, 0, 1, 2])); guard case .message(300, _, let m)? = try give([0x31, 44, 1, 3, 4]) else { return XCTFail() }; XCTAssertEqual(Array(m.b[m.at..<m.end]), [1, 2, 3, 4])
        guard case .message(_, _, let one)? = try give([0x31, 44, 1, 9]) else { return XCTFail() }; XCTAssertEqual(one.left, 1)
        XCTAssertThrowsError(try give([0x29, 44, 1, 255, 255, 255, 255, 1])); _ = try give([0x25, 44, 1, 3, 0, 1, 2]); XCTAssertThrowsError(try give([0x31, 44, 1, 3, 4]), "more than announced")
        sent = []; guard case .closed(300, _)? = try give([0x41, 44, 1]) else { return XCTFail() }; XCTAssertEqual(sent, [[0x41, 44, 1]]); XCTAssertNil(try give([0x31, 44, 1, 9]))
        let long = DynamicChannels.pack(7, [UInt8](repeating: 1, count: 4000)); XCTAssertEqual(long.map(\.count), [1506, 1502, 1002]); XCTAssertEqual(Array(long[0].prefix(6)), [0x28, 7, 0xA0, 0x0F, 0, 0])
    }

    // MARK: long streams and hostile ones
    /// A small compressor: literals and matches of the last few distances, by the code table of 3.1.9.1.2.
    func compress(_ v: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [0x24], n = 0
        func bits(_ x: Int, _ c: Int) { for i in stride(from: c - 1, through: 0, by: -1) { if n % 8 == 0 { out.append(0) }; if x >> i & 1 != 0 { out[out.count - 1] |= 0x80 >> UInt8(n % 8) }; n += 1 } }
        var i = 0
        while i < v.count {
            var best = 0, back = 0
            for d in 1...min(31, max(1, i)) where i >= d { var k = 0; while i + k < v.count, k < 200, v[i + k - d] == v[i + k] { k += 1 }; if k > best { best = k; back = d } }
            if best >= 3 {
                bits(17, 5); bits(back, 5)
                if best == 3 { bits(0, 1) } else { var e = 1; while best >= 4 << e { e += 1 }; bits((1 << e) - 1, e); bits(0, 1); bits(best - (2 << e), e + 1) }
                i += best
            } else { bits(Int(v[i]), 9); i += 1 }
        }
        return out + [UInt8((8 - n % 8) % 8)]
    }
    func testLongCompressedStreams() throws {
        let text = Array((0..<900).map { "line \($0) of plain text, spoken by nobody\n" }.joined().utf8), noise = (0..<20_000).map { _ in UInt8.random(in: 0...255) }, runs = (0..<30_000).map { UInt8($0 / 700 % 7) }
        let z = Zgfx()
        for v in [text, noise, runs, [UInt8](repeating: 255, count: 5000), [UInt8](repeating: 0, count: 5000)] {
            for n in [32, 64, 200, v.count] { var d = In([0xE0] + compress(Array(v[..<n]))); XCTAssertEqual(try z.decompress(&d, limit: 1 << 20), Array(v[..<n])) }
        }
    }
    func testMutatedPicturesNeverTrap() throws {
        let tile = progressive([(0xCCC5, 0, 0), (0xCCC6, 1, 0), (0xCCC7, 1, 0)], [Rect(0, 0, 100, 64)]), example = hex(Self.rlex), surface = pdu(9, le(1, 2) + le(128, 2) + le(64, 2) + [0x20]) + pdu(15, le(1, 2) + le(0, 10))
        for (round, body) in [pdu(2, le(1, 2) + le(9, 2) + le(0, 4) + [0x20] + le(tile.count, 4) + tile), pdu(1, le(1, 2) + le(8, 2) + [0x20] + rect(0, 0, 78, 17) + le(example.count, 4) + example)].enumerated() {
            let fine = Graphics(); try fine.receive(raw(surface + body)); XCTAssertEqual(fine.codecs.count, 1)
            for _ in 0..<(round == 0 ? 400 : 4000) { var b = body; for _ in 0..<3 { b[Int.random(in: 15..<b.count)] = .random(in: 0...255) }; let g = Graphics(); try? g.receive(raw(surface + b)) }
        }
    }
    func testBigMessagesInPiecesTakeLinearTime() throws {
        var c = DynamicChannels(), last = 0; func give(_ b: [UInt8]) throws { var d = In(b); if case .message(_, _, let m)? = try c.receive(&d, takes: { _ in true }, send: { _ in }) { last = m.left } }
        try give([0x10, 7] + Array(DynamicChannels.graphics.utf8) + [0]); let total = 24 << 20, piece = [0x30, 7] + [UInt8](repeating: 1, count: 1580), t = Date()
        try give([0x28, 7] + le(total, 4)); var n = 0; while n < total { let k = min(1580, total - n); try give(Array(piece[..<(k + 2)])); n += k }
        XCTAssertEqual(last, total); XCTAssertLessThan(Date().timeIntervalSince(t), 3, "it took 8 s and more when each piece copied the rest")
        // Any other channel holds little, and there are few of them.
        try give([0x10, 8] + Array(DynamicChannels.display.utf8) + [0]); XCTAssertThrowsError(try give([0x28, 8] + le(1 << 20, 4)))
        XCTAssertThrowsError(try { for i in 10..<30 { try give([0x10, UInt8(i)] + Array(DynamicChannels.display.utf8) + [0]) } }())
    }
    func testAClosedTabDoesNotFinishAMessage() throws {
        // Overlapping pictures inside one rectangle: refused, and stopped at once when asked to.
        func sub(_ w: Int, _ h: Int) -> [UInt8] { let v = [UInt8(5), 5, 255] + le(w * h - 4, 4) + [5, 5, 5, 5], b = le(v.count, 4) + le(v.count, 4) + le(v.count, 4) + le(0, 4) + [1, 0, 0, 0] + v + v + v; return le(0, 4) + le(w, 2) + le(h, 2) + le(b.count, 4) + [1] + b }
        let one = sub(512, 512), all = [UInt8](repeating: 0, count: 2) + le(0, 8) + le(one.count * 40, 4) + (0..<40).flatMap { _ in one }, fb = Framebuffer(width: 512, height: 512)
        var d = In(all); XCTAssertThrowsError(try ClearCodec().decode(&d, Rect(0, 0, 512, 512), into: fb)); var asked = 0
        d = In(all); try ClearCodec().decode(&d, Rect(0, 0, 512, 512), into: fb) { asked += 1; return asked > 1 }; XCTAssertEqual(asked, 2)
        let s = ProgressiveSurface(width: 200, height: 130); var dirty = Dirty()
        var many = In(progressive([(0xCCC5, 0, 0)], (0..<5000).map { _ in Rect(0, 0, 9, 9) })); XCTAssertThrowsError(try s.decode(&many, into: Framebuffer(width: 200, height: 130), dirty: &dirty) { false })
        // Thin surfaces count as the tiles they need.
        let g = Graphics(); XCTAssertThrowsError(try { for i in 0..<4000 { try g.receive(raw(pdu(9, le(i, 2) + le(1, 2) + le(1024, 2) + [0x20]))) } }())
        let wide = Graphics(); XCTAssertThrowsError(try { for i in 0..<40 { try wide.receive(raw(pdu(9, le(i, 2) + le(1, 2) + le(65535, 2) + [0x20]))) } }())
    }
    /// All three compressed kinds through the pipeline itself.
    func testCodecsThroughThePipeline() throws {
        let g = Graphics(), want = [UInt8](Data(base64Encoded: Self.picture)!), set = [UInt8](Data(base64Encoded: Self.tile)!); var px: UInt32 = 0
        g.onPresent = { f, _, _, _ in px = f.px[20 * f.width + 10] }
        try g.receive(raw(pdu(9, le(1, 2) + le(128, 2) + le(64, 2) + [0x20]) + pdu(15, le(1, 2) + le(0, 10))))
        func near() -> Bool { (0..<3).allSatisfy { abs(Int(px >> UInt32(8 * $0) & 255) - Int(want[(20 * 64 + 10) * 4 + $0])) <= 1 } }
        let rfx = [0xC6, 0xCC, 23, 0, 0, 0, 1, 0, 1, 1, 0, 0, 0, 0, 0, 64, 0, 64, 0, 0xC1, 0xCA, 1, 0] + set
        try g.receive(raw(pdu(1, le(1, 2) + le(3, 2) + [0x20] + rect(0, 0, 64, 64) + le(rfx.count, 4) + rfx))); XCTAssertTrue(near())
        let text = hex(Self.rlex); try g.receive(raw(pdu(1, le(1, 2) + le(8, 2) + [0x20] + rect(0, 10, 78, 27) + le(text.count, 4) + text))); XCTAssertFalse(near())
        let p = progressive([(0xCCC5, 0, 0)], [Rect(0, 0, 64, 64)]); try g.receive(raw(pdu(2, le(1, 2) + le(9, 2) + le(0, 4) + [0x20] + le(p.count, 4) + p))); XCTAssertTrue(near())
        XCTAssertEqual(g.codecs, ["remotefx": 1, "clear": 1, "progressive": 1])
    }
    func testMappingAnEmptySurfaceShowsNothing() throws {
        let g = Graphics(); var shown = 0, frames = 0; g.onPresent = { _, _, _, _ in shown += 1 }; g.onFrame = { frames += 1 }
        try g.receive(raw(pdu(14, le(64, 4) + le(48, 4) + [UInt8](repeating: 0, count: 324)) + pdu(9, le(7, 2) + le(64, 2) + le(48, 2) + [0x20]) + pdu(15, le(7, 2) + le(0, 10)))); XCTAssertEqual([shown, frames], [0, 0])
        var area = 0; g.onPresent = { _, d, _, _ in shown += 1; area = d.rects.reduce(0) { $0 + $1.area } }
        try g.receive(raw(pdu(4, le(7, 2) + [1, 2, 3, 0] + le(1, 2) + rect(0, 0, 8, 8)))); XCTAssertEqual([shown, frames], [1, 1]); XCTAssertEqual(area, 64 * 48, "whole the first time: nothing of the old screen stays round it")
        try g.receive(raw(pdu(4, le(7, 2) + [1, 2, 3, 0] + le(1, 2) + rect(0, 0, 8, 8)))); XCTAssertEqual(area, 64); shown = 1; frames = 1
        try g.receive(raw(pdu(15, le(7, 2) + le(0, 10)))); XCTAssertEqual([shown, frames], [2, 2], "one that has a picture is shown whole where it goes")
    }
    /// The last surface mapped is on top, and a screen that shrinks and grows again gets back what its surfaces hold.
    func testSurfacesInOrderAndAfterAnotherSize() throws {
        for _ in 0..<12 {
            let g = Graphics(); var order: [UInt32] = []; g.onPresent = { f, _, _, _ in order.append(f.px[0] & 255) }
            func make(_ id: Int) -> [UInt8] { pdu(9, le(id, 2) + le(64, 2) + le(48, 2) + [0x20]) + pdu(15, le(id, 2) + le(0, 10)) }
            try g.receive(raw((1...5).flatMap(make) + pdu(11, le(0, 8)) + (1...5).flatMap { pdu(4, le($0, 2) + [UInt8($0), 0, 0, 0] + le(1, 2) + rect(0, 0, 64, 48)) } + pdu(12, le(0, 4)))); XCTAssertEqual(order, [1, 2, 3, 4, 5])
        }
        let c = try RemoteTests().session(dynamic: true); try open(c, 7, DynamicChannels.graphics)
        func reset(_ w: Int, _ h: Int) -> [UInt8] { pdu(14, le(w, 4) + le(h, 4) + [UInt8](repeating: 0, count: 324)) }
        try dyn(c, [0x30, 7, 0xE0, 4] + reset(96, 80) + pdu(9, le(1, 2) + le(96, 2) + le(80, 2) + [0x20]) + pdu(15, le(1, 2) + le(0, 10)) + pdu(4, le(1, 2) + [9, 8, 7, 0] + le(1, 2) + rect(0, 0, 96, 80)))
        try dyn(c, [0x30, 7, 0xE0, 4] + reset(64, 64)); try dyn(c, [0x30, 7, 0xE0, 4] + reset(96, 80)); XCTAssertEqual(c.fb.px[79 * 96 + 95], 0xFF070809)
        // The same by way of a new demand active.
        func demand(_ w: Int, _ h: Int) throws {
            let caps = le(2, 2) + le(28, 2) + le(0, 8) + le(w, 2) + le(h, 2) + le(0, 12), b = le(18 + caps.count, 2) + [0x11, 0, 0xEA, 3] + le(1, 4) + le(0, 2) + le(caps.count + 4, 2) + le(1, 2) + le(0, 2) + caps, n = b.count + 15
            try feed(c, [3, 0, UInt8(n >> 8), UInt8(n & 255), 2, 0xF0, 0x80, 0x68, 0, 1, 3, 0xEB, 0x70, 0x80 | UInt8(b.count >> 8), UInt8(b.count & 255)] + b)
        }
        try demand(64, 64); XCTAssertEqual(c.fb.width, 64); try demand(96, 80); XCTAssertEqual(c.fb.width, 96); XCTAssertEqual(c.fb.px[79 * 96 + 95], 0xFF070809)
    }
    /// First pass without the low bits, then the upgrade that brings them: exact, for both wavelets.
    func testUpgradeIsExact() {
        for bands in [RemoteFX.plain, RemoteFX.extrapolated] {
            let v = (0..<4096).map { _ -> Int in Int.random(in: 0..<4) > 0 ? 0 : .random(in: -60...60) }, cut = 2, ll = bands[9]
            var firstPass = [Int16](repeating: 0, count: 4096), signs = [Int](repeating: 0, count: 4096)
            for i in 0..<4096 { firstPass[i] = Int16(i >= ll.at ? v[i] >> cut : v[i].signum() * (abs(v[i]) >> cut)); signs[i] = i >= ll.at ? 1 : Int(firstPass[i]).signum() }
            var sent = firstPass; for i in ((ll.at + 1)..<4096).reversed() { sent[i] = firstPass[i] &- firstPass[i - 1] }
            // Raw bits where the sign is known, run lengths where it was zero.
            var raw: [Int] = [], srl: [Int] = [], kp = 8, zeros = 0
            func end() { srl.append(1); for b in stride(from: (kp >> 3) - 1, through: 0, by: -1) { srl.append(zeros >> b & 1) }; kp = max(0, kp - 6); zeros = 0 }
            for i in 0..<4096 {
                if signs[i] != 0 { let low = i >= ll.at ? v[i] & 3 : abs(v[i]) & 3; raw += [low >> 1, low & 1]; continue }
                if v[i] == 0 { zeros += 1; if zeros == 1 << (kp >> 3) { srl.append(0); kp = min(80, kp + 4); zeros = 0 }; continue }
                end(); srl.append(v[i] < 0 ? 1 : 0); let m = abs(v[i]); srl += [Int](repeating: 0, count: m - 1); if m < 3 { srl.append(1) }
            }
            if zeros > 0 { srl.append(0) }
            func pack(_ b: [Int]) -> In { var o = [UInt8](repeating: 0, count: b.count / 8 + 2); for (i, x) in b.enumerated() where x != 0 { o[i / 8] |= 0x80 >> UInt8(i % 8) }; return In(o) }
            let t = ProgressiveSurface.Tile(), room = UnsafeMutablePointer<Int16>.allocate(capacity: 4096); defer { room.deallocate() }; t.remember()
            ProgressiveSurface.first(t, 0, [UInt8](repeating: 2, count: 10), In(encode(sent)), bands, room)
            ProgressiveSurface.upgrade(t, 0, [UInt8](repeating: 0, count: 10), pack(srl), pack(raw), bands)
            XCTAssertEqual((0..<4096).map { Int(t.q[$0]) }, v)
        }
    }

    // MARK: in a session
    func feed(_ c: RemoteEngine, _ b: [UInt8]) throws { try b.withUnsafeBufferPointer { try c.feed($0) } }
    func dyn(_ c: RDPClient, _ m: [UInt8], split: Bool = false) throws {
        for (flags, part) in split ? [(1, m[..<3]), (2, m[3...])] : [(3, m[...])] {
            let b = le(m.count, 4) + le(flags, 4) + part, n = b.count + 15
            try feed(c, [3, 0, UInt8(n >> 8), UInt8(n & 255), 2, 0xF0, 0x80, 0x68, 0, 1, 3, 0xED, 0x70, 0x80 | UInt8(b.count >> 8), UInt8(b.count & 255)] + b)
        }
    }
    /// What went out on the dynamic channel.
    func dyns(_ o: [UInt8]) -> [[UInt8]] {
        var at = 0, r: [[UInt8]] = []
        while at + 12 < o.count, o[at] == 3 { let n = Int(o[at + 2]) << 8 | Int(o[at + 3]); if o[at + 10] == 3, o[at + 11] == 0xED { r.append(Array(o[(at + 23)..<(at + n)])) }; at += n }
        return r
    }
    func open(_ c: RDPClient, _ id: UInt8, _ name: String) throws { try dyn(c, [0x10, id] + Array(name.utf8) + [0]) }
    let caps: [UInt8] = [0x30, 9, 5, 0, 0, 0, 20, 0, 0, 0, 1, 0, 0, 0, 0, 32, 0, 0, 0, 32, 0, 0]

    func testTheDesktopFollowsThePane() throws {
        let c = try RemoteTests().session(dynamic: true)
        c.resize(width: 1001, height: 700, scale: 200); XCTAssertEqual(c.takeOutput(), [], "no channel yet: nothing to ask with")
        try open(c, 9, DynamicChannels.display); XCTAssertEqual(dyns(c.takeOutput()), [[0x10, 9, 0, 0, 0, 0]], "nor before it has said what it can")
        try dyn(c, caps, split: true); let o = dyns(c.takeOutput()); XCTAssertEqual(o.count, 1, "the size asked for meanwhile goes now")
        let one = [2, 56, 40, 1, 1, 0, 0, 1000, 700, 0, 0, 0, 200, 180].flatMap { le($0, 4) }; XCTAssertEqual(o.first, [0x30, 9] + one)
        c.resize(width: 1001, height: 700, scale: 200); XCTAssertEqual(c.takeOutput(), [], "asked once")
        c.resize(width: 64, height: 64, scale: 100); XCTAssertEqual(dyns(c.takeOutput()).first?[30..<38], (le(200, 4) + le(200, 4))[...], "never below what is allowed")
        try dyn(c, [0x40, 9]); _ = c.takeOutput(); c.resize(width: 900, height: 700, scale: 200); XCTAssertEqual(c.takeOutput(), [], "the channel is gone")
        // More than the server can do is not asked for.
        let s = try RemoteTests().session(dynamic: true); try open(s, 9, DynamicChannels.display); try dyn(s, Array(caps[..<14]) + le(800, 4) + le(600, 4)); _ = s.takeOutput()
        s.resize(width: 2000, height: 1000, scale: 200); XCTAssertEqual(s.takeOutput(), []); s.resize(width: 800, height: 600, scale: 200); XCTAssertEqual(dyns(s.takeOutput()).count, 1)
        // The channel goes and comes back: what the pane wants still holds.
        let again = try RemoteTests().session(dynamic: true); try open(again, 9, DynamicChannels.display); try dyn(again, caps); again.resize(width: 1000, height: 700, scale: 200); XCTAssertEqual(dyns(again.takeOutput()).count, 2)
        try dyn(again, [0x40, 9]); try open(again, 10, DynamicChannels.display); _ = again.takeOutput(); try dyn(again, [0x30, 10] + caps[2...]); XCTAssertEqual(dyns(again.takeOutput()).first?.prefix(2), [0x30, 10])
        // A server that sets another size is asked once more, not for ever.
        let own = try RemoteTests().session(dynamic: true); try open(own, 9, DynamicChannels.display); try dyn(own, caps); try open(own, 7, DynamicChannels.graphics); own.resize(width: 1000, height: 700, scale: 200); _ = own.takeOutput()
        func reset(_ w: Int, _ h: Int) throws -> Int { try dyn(own, [0x30, 7, 0xE0, 4] + pdu(14, le(w, 4) + le(h, 4) + [UInt8](repeating: 0, count: 324))); return dyns(own.takeOutput()).count }
        var now = 100.0; own.clock = { now }
        XCTAssertEqual(try reset(800, 600), 1); XCTAssertEqual(try reset(800, 600), 0); for _ in 0..<3 { own.resize(width: 1000, height: 700, scale: 200) }; XCTAssertEqual(own.takeOutput(), [], "a tab shown again asks nothing new")
        // It followed; much later it changes by itself: asked again, but not by a server that goes back and forth.
        XCTAssertEqual(try reset(1000, 700), 0); now += 60; XCTAssertEqual(try reset(800, 600), 1); XCTAssertEqual(try reset(1000, 700), 0); now += 1; XCTAssertEqual(try reset(800, 600), 1); XCTAssertEqual(try reset(1000, 700), 0); now += 1; XCTAssertEqual(try reset(800, 600), 0)
        // Made at the pane's size, as nearly every one is: nothing to ask once the picture is up.
        let made = try RemoteTests().session(dynamic: true, width: 1000, height: 700, scale: 200); try open(made, 9, DynamicChannels.display); try dyn(made, caps); try open(made, 7, DynamicChannels.graphics)
        try dyn(made, [0x30, 7, 0xE0, 4] + pdu(14, le(1000, 4) + le(700, 4) + [UInt8](repeating: 0, count: 324))); _ = made.takeOutput(); made.resize(width: 1000, height: 700, scale: 200); XCTAssertEqual(made.takeOutput(), [])
        own.resize(width: 900, height: 700, scale: 200); XCTAssertEqual(dyns(own.takeOutput()).count, 1); XCTAssertEqual(try reset(900, 700), 0)
    }
    func testAPictureThroughTheSession() throws {
        let c = try RemoteTests().session(dynamic: true), n = c.updates; try open(c, 7, DynamicChannels.graphics)
        let first = dyns(c.takeOutput()); XCTAssertEqual(first.count, 2); XCTAssertEqual(first.last?.prefix(4), [0x30, 7, 0x12, 0], "what we can do is told at once")
        let reset = pdu(14, le(96, 4) + le(80, 4) + [UInt8](repeating: 0, count: 324)), surface = pdu(9, le(1, 2) + le(96, 2) + le(80, 2) + [0x20]) + pdu(15, le(1, 2) + le(0, 2) + le(0, 4) + le(0, 4))
        let frame = pdu(11, le(0, 4) + le(1, 4)) + pdu(4, le(1, 2) + [9, 8, 7, 0] + le(1, 2) + rect(90, 70, 96, 80)) + pdu(12, le(1, 4))
        try dyn(c, [0x30, 7, 0xE0, 4] + reset + surface); XCTAssertEqual([c.fb.width, c.fb.height], [96, 80]); _ = c.takeDirty()
        try dyn(c, [0x30, 7, 0xE0, 4] + frame); XCTAssertEqual(c.fb.px[79 * 96 + 95], 0xFF070809); XCTAssertGreaterThan(c.updates, n); XCTAssertFalse(c.takeDirty().isEmpty)
        XCTAssertEqual(dyns(c.takeOutput()).count, 1, "acknowledged"); XCTAssertFalse(c.graphicsFailed)
        XCTAssertThrowsError(try dyn(c, [0x30, 7, 0xE0, 4, 1, 0, 0, 0, 7, 0, 0, 0])); XCTAssertTrue(c.graphicsFailed, "the tab connects again without it")
        // A new channel opened before the old one closes: the new one is the one that counts.
        let two = try RemoteTests().session(dynamic: true); try open(two, 7, DynamicChannels.graphics); try open(two, 8, DynamicChannels.graphics); try dyn(two, [0x40, 7]); _ = two.takeOutput()
        try dyn(two, [0x30, 8, 0xE0, 4] + reset + surface + frame); XCTAssertEqual(two.fb.px[79 * 96 + 95], 0xFF070809); XCTAssertEqual(dyns(two.takeOutput()).count, 1)
        // Without the pipeline: not announced, and turned down if offered all the same.
        let plain = try RemoteTests().session(dynamic: true, graphics: false); try open(plain, 7, DynamicChannels.graphics); XCTAssertEqual(dyns(plain.takeOutput()), [[0x10, 7, 5, 0x40, 0, 0x80]])
        var cfg = RDPClient.Config(host: "h", user: "", password: nil, width: 64, height: 64); let on = RDPClient.clientData(cfg, selected: 1); cfg.graphics = false; let off = RDPClient.clientData(cfg, selected: 1)
        XCTAssertEqual(zip(on, off).filter { $0 != $1 }.map { $0.0 &- $0.1 }, [1])
    }
    /// Black at first is still loading; black for good is a sleeping screen and is shown.
    func testShownOnceThereIsSomethingToSee() {
        let t = RemoteTests(), hello = RemoteTests.hello + [1, 1, 0, 0, 0, 0, 0, 8, 0, 4] + [UInt8](repeating: 0, count: 20)
        func picture(_ c: UInt8) -> [UInt8] { [0, 0, 0, 1, 0, 0, 0, 0, 0, 8, 0, 4, 0, 0, 0, 0] + [UInt8](repeating: c, count: 128) }
        for (last, patience, empty, from, to) in [(UInt8(90), 60_000.0, 60_000.0, 0.3, 3.0), (0, 700, 60_000, 0.6, 3.0), (1, 60_000, 400, 0.3, 3.0)] {
            let shown = expectation(description: "shown"), port = t.server { s in
                write(s, hello, hello.count); if last == 1 { sleep(2); return }; usleep(100_000); write(s, picture(0), 144); usleep(400_000); write(s, picture(last), 144); sleep(2)
            }
            let l = RemoteLink(host: "127.0.0.1", port: port, engine: RFBClient()), t0 = Date(), order = RemoteTests.Box(); l.blackPatience = patience; l.emptyPatience = empty
            l.onEvent = { if case .ready = $0 { order.add("ready") }; if case .shown = $0 { order.add("shown"); shown.fulfill() } }; l.start(); wait(for: [shown], timeout: to)
            XCTAssertGreaterThan(Date().timeIntervalSince(t0), from); XCTAssertEqual(order.all, ["ready", "shown"]); l.stop()
        }
    }
    static let tile = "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"
    static let picture = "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"
}
