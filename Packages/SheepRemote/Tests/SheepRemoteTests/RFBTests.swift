import XCTest
import CZ
@testable import SheepRemote
@testable import SheepRemoteCore

final class RFBTests: XCTestCase {
    /// A server's half of the conversation up to the first message.
    func connected(_ w: Int, _ h: Int) throws -> RFBClient {
        let c = RFBClient()
        var b = Array("RFB 003.008\n".utf8) + [1, 1, 0, 0, 0, 0]
        b += [UInt8(w >> 8), UInt8(w & 255), UInt8(h >> 8), UInt8(h & 255)] + [UInt8](repeating: 0, count: 16) + [0, 0, 0, 1, 65]
        // One byte at a time: every length check must hold.
        for x in b { try [x].withUnsafeBufferPointer { try c.feed($0) } }
        XCTAssertTrue(c.ready); XCTAssertEqual(c.name, "A"); _ = c.takeOutput()
        return c
    }
    func send(_ c: RFBClient, _ b: [UInt8]) throws { try b.withUnsafeBufferPointer { try c.feed($0) } }
    func zlib(_ b: [UInt8]) -> [UInt8] {
        var z = z_stream(), o = [UInt8](repeating: 0, count: b.count + 100); var i = b
        deflateInit_(&z, 6, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        i.withUnsafeMutableBufferPointer { p in o.withUnsafeMutableBufferPointer { q in
            z.next_in = p.baseAddress; z.avail_in = UInt32(p.count); z.next_out = q.baseAddress; z.avail_out = UInt32(q.count); deflate(&z, Z_SYNC_FLUSH) } }
        let n = o.count - Int(z.avail_out); deflateEnd(&z); return Array(o[..<n])
    }
    func zrle(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ tiles: [UInt8]) -> [UInt8] {
        let d = zlib(tiles)
        return [0, 0, 0, 1, 0, UInt8(x), 0, UInt8(y), 0, UInt8(w), 0, UInt8(h), 0, 0, 0, 16, 0, 0, UInt8(d.count >> 8), UInt8(d.count & 255)] + d
    }
    let R: UInt32 = 0xFFFF_0000, B: UInt32 = 0xFF00_00FF
    func testSubencodings() throws {
        let r: [UInt8] = [0, 0, 255], b: [UInt8] = [255, 0, 0]
        for (name, tile, want) in [
            ("solid", [1] + r, [R, R, R, R, R, R]),
            ("raw", [0] + r + b + r + b + r + b, [R, B, R, B, R, B]),
            ("packed", [2] + r + b + [0b0100_0000, 0b1010_0000], [R, B, R, B, R, B]),
            ("rle", [128] + r + [3] + b + [1], [R, R, R, R, B, B]),
            ("palette rle", [130] + r + b + [0, 129, 4], [R, B, B, B, B, B]),
        ] as [(String, [UInt8], [UInt32])] {
            let c = try connected(8, 4); try send(c, zrle(1, 1, 3, 2, tile))
            var got: [UInt32] = []; for y in 1...2 { for x in 1...3 { got.append(c.fb.px[y * 8 + x]) } }
            XCTAssertEqual(got, want, name)
        }
    }
    func testHostileInputThrows() throws {
        for tile in [[128, 0, 0, 255, 200], [130, 0, 0, 0, 0, 0, 0, 5], [17], [0, 1, 2]] as [[UInt8]] {
            let c = try connected(8, 4); XCTAssertThrowsError(try send(c, zrle(0, 0, 3, 2, tile)))
        }
        let c = try connected(8, 4); XCTAssertThrowsError(try send(c, zrle(6, 0, 3, 2, [1, 0, 0, 0])), "outside the screen")
        let d = try connected(8, 4); XCTAssertThrowsError(try send(d, [0, 0, 0, 1, 0, 0, 0, 0, 0, 2, 0, 2, 0, 0, 0, 1, 0, 7, 0, 0]), "copy from outside")
    }
    /// Our inflate against the OS's zlib: one long stream, flushed in pieces, every level and strategy.
    func testInflateMatchesZlib() throws {
        for level in [0, 1, 6, 9] as [Int32] { for strategy in [Z_DEFAULT_STRATEGY, Z_HUFFMAN_ONLY, Z_FIXED] {
            var z = z_stream(); deflateInit2_(&z, level, Z_DEFLATED, 15, 8, strategy, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
            let inf = Inflate(); var seed: UInt64 = 7
            func rnd() -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int(seed >> 33) }
            for size in [1, 5, 300, 70000, 2, 200000, 40, 1500] {
                var src = [UInt8](); while src.count < size { if rnd() % 3 == 0, src.count > 50 { let k = rnd() % 40; src += src[k..<(k + 9)] } else { src.append(UInt8(rnd() % (size % 2 == 0 ? 256 : 7))) } }
                src = Array(src[..<size]); let keep = src; var o = [UInt8](repeating: 0, count: size * 2 + 200)
                src.withUnsafeMutableBufferPointer { p in o.withUnsafeMutableBufferPointer { q in z.next_in = p.baseAddress; z.avail_in = UInt32(size); z.next_out = q.baseAddress; z.avail_out = UInt32(q.count); deflate(&z, Z_SYNC_FLUSH) } }
                let made = Array(o[..<(o.count - Int(z.avail_out))])
                let got = try made.withUnsafeBufferPointer { Array(try inf.append($0, limit: size % 3 == 0 ? size : size * 20)) }
                XCTAssertEqual(got, keep, "level \(level) strategy \(strategy) size \(size)")
            }
            deflateEnd(&z)
        } }
    }
    /// Longest matches all the way through several buffer growths, with a limit far above: it once wrote 242 bytes past the end.
    func testInflateGrowsInTime() throws {
        let src = [UInt8](repeating: 65, count: 5_000_000); var o = [UInt8](repeating: 0, count: 100_000), n = uLongf(100_000); compress2(&o, &n, src, uLong(src.count), 9)
        for lead in 0..<40 {
            let inf = Inflate(); var z = z_stream(); deflateInit_(&z, 9, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)); var a = (0..<lead).map { UInt8($0) } + src[..<700_000], b = [UInt8](repeating: 0, count: 9000)
            a.withUnsafeMutableBufferPointer { p in b.withUnsafeMutableBufferPointer { q in z.next_in = p.baseAddress; z.avail_in = UInt32(p.count); z.next_out = q.baseAddress; z.avail_out = 9000; deflate(&z, Z_SYNC_FLUSH) } }
            let got = try b[..<(9000 - Int(z.avail_out))].withUnsafeBufferPointer { let g = try inf.append($0, limit: 1 << 26); return g.count == a.count && memcmp(g.baseAddress!, a, a.count) == 0 }; deflateEnd(&z); XCTAssertTrue(got)
        }
        XCTAssertThrowsError(try o[..<Int(n)].withUnsafeBufferPointer { try Inflate().append($0, limit: 4_999_999) })
    }
    func testInflateSurvivesGarbage() {
        var seed: UInt64 = 3
        for _ in 0..<3000 { let b: [UInt8] = [0x78, 0x9C] + (0..<60).map { _ in seed = seed &* 6364136223846793005 &+ 1; return UInt8(seed >> 56) }
            _ = try? b.withUnsafeBufferPointer { try Inflate().append($0, limit: 5000) } }
    }
    func testHalfAnUpdateIsNotPainted() throws {
        let c = try connected(8, 4); _ = c.takeDirty()
        var b = zrle(1, 1, 3, 2, [1, 0, 0, 255]); b[3] = 2
        try send(c, b); XCTAssertTrue(c.dirty.isEmpty)
        try send(c, [0, 0, 0, 0, 0, 1, 0, 1, 0, 0, 0, 0, 1, 2, 3, 0]); XCTAssertEqual(c.dirty.rects.count, 2)
    }
    func testPausedAsksForNothing() throws {
        let c = try connected(8, 4); c.setPaused(true)
        try send(c, [0, 0, 0, 0]); XCTAssertEqual(c.takeOutput(), [])
        c.setPaused(false); XCTAssertEqual(c.takeOutput().first, 3)
    }
    func testDirtyStaysSmall() {
        var d = Dirty(); for i in 0..<500 { d.add(Rect(i * 7 % 300, i * 13 % 200, 5, 5)) }
        XCTAssertLessThanOrEqual(d.rects.count, 32)
    }
    func testKeys() {
        func v(_ k: UInt16, _ m: Mods, _ t: KeyPlan.Target = .pc) -> KeyPlan.Verdict { KeyPlan.verdict(keyCode: k, mods: m, target: t) }
        for (k, sc) in [(8, 0x2E), (9, 0x2F), (7, 0x2D), (0, 0x1E), (6, 0x2C), (3, 0x21)] as [(UInt16, UInt32)] {
            guard case .send(let m, let key) = v(k, .command) else { return XCTFail() }
            XCTAssertEqual(m, [.control]); XCTAssertEqual(key.scancode, sc)
            guard case .send(let mm, _) = v(k, .command, .mac) else { return XCTFail() }
            XCTAssertEqual(mm, [.windows])
        }
        for k in [17, 13, 40, 12, 18, 29] as [UInt16] { XCTAssertEqual(v(k, .command), .app); XCTAssertEqual(v(k, .command, .mac), .app) }
        XCTAssertEqual(v(8, .control), .send(mods: [.control], key: RemoteKey(0x2E, 0x63)))
        XCTAssertEqual(v(123, .command), .send(mods: [], key: RemoteKey(0xC7, 0xFF50)))
        XCTAssertEqual(v(6, [.command, .shift]), .send(mods: [.control], key: RemoteKey(0x15, 0x79)))
        XCTAssertEqual(v(2, [.command, .shift]), .app)
        XCTAssertEqual(v(8, [.command, .shift]), .send(mods: [.control, .shift], key: RemoteKey(0x2E, 0x63)))
        XCTAssertEqual(v(44, .command), .send(mods: [.control], key: RemoteKey(0x35, 0x2F)))
        // By the letter on the layout: German ⌘Z and ⌘Y, French ⌘Q; Thai and digits by place.
        XCTAssertEqual(KeyPlan.chordKey(keyCode: 16, letter: "z"), 6); XCTAssertEqual(KeyPlan.chordKey(keyCode: 6, letter: "y"), 16); XCTAssertEqual(KeyPlan.chordKey(keyCode: 0, letter: "Q"), 12)
        XCTAssertEqual(KeyPlan.chordKey(keyCode: 9, letter: "อ"), 9); XCTAssertEqual(KeyPlan.chordKey(keyCode: 18, letter: "&"), 18); XCTAssertEqual(KeyPlan.chordKey(keyCode: 9, letter: nil), 9); XCTAssertEqual(KeyPlan.chordKey(keyCode: 9, letter: "\u{16}"), 9)
        func letter(_ c: String?, _ p: String?, _ cmd: Bool) -> String? { KeyPlan.chordLetter(characters: c, plain: p, command: cmd) }
        XCTAssertEqual(letter("c", "j", true), "c", "Dvorak, QWERTY under ⌘"); XCTAssertEqual(letter("\u{3}", "c", false), "c"); XCTAssertEqual(letter("√", "v", true), "v"); XCTAssertEqual(letter("แ", "แ", true), "แ")
        XCTAssertEqual(KeyPlan.optionText("@"), "@"); XCTAssertNil(KeyPlan.optionText("å")); XCTAssertNil(KeyPlan.optionText("")); XCTAssertNil(KeyPlan.optionText("\r"))
        // A PC keyboard on this Mac: its Insert is the Mac's Help, Print Screen F13, Scroll Lock F14.
        for (k, key) in [(114, RemoteKey(0xD2, 0xFF63)), (105, RemoteKey(0xB7, 0xFF61)), (107, RemoteKey(0x46, 0xFF14)), (110, RemoteKey(0xDD, 0xFF67))] as [(UInt16, RemoteKey)] {
            XCTAssertEqual(v(k, []), .send(mods: [], key: key)); XCTAssertEqual(v(k, .shift), .send(mods: [.shift], key: key)); XCTAssertEqual(v(k, .control), .send(mods: [.control], key: key)) }
        // ⌃ with the number pad's signs zooms; without a chord they stay text.
        XCTAssertEqual(v(69, .control), .send(mods: [.control], key: RemoteKey(0x4E, 0xFFAB))); XCTAssertEqual(v(78, .command), .send(mods: [.control], key: RemoteKey(0x4A, 0xFFAD)))
        for (k, c) in [(67, "*"), (69, "+"), (75, "/"), (78, "-"), (83, "1"), (65, ".")] as [(UInt16, String)] { XCTAssertEqual(KeyPlan.text(keyCode: k, shift: false, characters: c), c) }
        XCTAssertNil(KeyPlan.text(keyCode: 114, shift: false, characters: "\u{F746}")); XCTAssertNil(KeyPlan.text(keyCode: 76, shift: false, characters: "\u{3}"))
        XCTAssertEqual(Set(KeyPlan.keys.values.map(\.scancode)).count, KeyPlan.keys.count, "one key, one scan code")
    }
    /// All of a Mac's screens are one: two of 6K are 41 million pixels.
    func testSeveralLargeScreens() throws {
        XCTAssertEqual(try connected(12032, 3384).fb.width, 12032); XCTAssertEqual(try connected(15360, 2880).fb.height, 2880); XCTAssertThrowsError(try connected(16384, 4097))
    }
    /// Rows copied by a program that ends them with CR alone.
    func testEveryLineEndIsOne() throws {
        let c = try connected(8, 8); XCTAssertTrue(c.offerClipboard("a\rb\r\nc\nd\r", then: {})); XCTAssertEqual(c.takeOutput(), [6, 0, 0, 0, 0, 0, 0, 8] + Array("a\nb\nc\nd\n".utf8))
        let r = try RemoteTests().session(); try RemoteTests().clip(r, 1, 0, []); _ = r.takeOutput(); XCTAssertTrue(r.offerClipboard("a\rb\r\nc\nd\r", then: {})); _ = r.takeOutput()
        try RemoteTests().clip(r, 4, 0, [13, 0, 0, 0]); let answer = try XCTUnwrap(RemoteTests().clips(r.takeOutput()).first { $0.0 == 5 })
        XCTAssertEqual(answer.2, Array("a\r\nb\r\nc\r\nd\r\n\0".utf16).flatMap { [UInt8($0 & 255), UInt8($0 >> 8)] })
    }
    /// The keysym is what counts in RFB: Shift down and "a" is still an "a" to a server that goes by the book.
    func testShiftGoesIntoTheKeysym() throws {
        let c = try connected(8, 8); func sym(_ k: RemoteKey, _ d: Bool) -> [UInt8] { c.key(k, down: d); return Array(c.takeOutput().suffix(4)) }
        _ = sym(.shift, true); XCTAssertEqual(sym(RemoteKey(0x1E, 0x61), true), [0, 0, 0, 0x41]); XCTAssertEqual(sym(RemoteKey(0x02, 0x31), true), [0, 0, 0, 0x21]); XCTAssertEqual(sym(RemoteKey(0xCB, 0xFF51), true), [0, 0, 0xFF, 0x51])
        _ = sym(.shift, false); XCTAssertEqual(sym(RemoteKey(0x1E, 0x61), true), [0, 0, 0, 0x61])
    }
}
