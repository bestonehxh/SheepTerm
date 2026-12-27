import Carbon
import CommonCrypto
import CryptoKit
import Security
import XCTest
@testable import SheepRemote
@testable import SheepRemoteCore

func commonCrypt(_ alg: CCAlgorithm, _ key: [UInt8], _ d: [UInt8], decrypt: Bool = false) -> [UInt8] {
    var o = [UInt8](repeating: 0, count: d.count + 16), n = 0
    XCTAssertEqual(CCCrypt(CCOperation(decrypt ? kCCDecrypt : kCCEncrypt), alg, CCOptions(alg == CCAlgorithm(kCCAlgorithmRC4) ? 0 : kCCOptionECBMode), key, key.count, nil, d, d.count, &o, o.count, &n), 0); return Array(o[..<n])
}

/// Our own primitives against another implementation, and one test for each bug found in review.
final class HardeningTests: XCTestCase {
    func feed(_ c: RemoteEngine, _ b: [UInt8]) throws { try b.withUnsafeBufferPointer { try c.feed($0) } }
    func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }

    func testPrimitivesAgainstCommonCrypto() {
        XCTAssertEqual(hex(md4([])), "31d6cfe0d16ae931b73c59d7e0c089c0"); XCTAssertEqual(hex(md4(Array("abc".utf8))), "a448017aaf21d8525fc10ae87aa6729d")
        XCTAssertEqual(hex(md5(Array("abc".utf8))), "900150983cd24fb0d6963f7d28e17f72"); XCTAssertEqual(hex(sha1(Array("abc".utf8))), "a9993e364706816aba3e25717850c26c9cd0d89d")
        for n in 0..<200 {
            let d = random(n); var o = [UInt8](repeating: 0, count: 16); CC_MD4(d, CC_LONG(n), &o); XCTAssertEqual(md4(d), o, "MD4 of \(n) bytes")
        }
        for _ in 0..<300 {
            let k8 = random(8), k16 = random(16), d = random(48)
            XCTAssertEqual(DES.encrypt(key: k8, d), commonCrypt(CCAlgorithm(kCCAlgorithmDES), k8, d)); XCTAssertEqual(AES128.encrypt(key: k16, d), commonCrypt(CCAlgorithm(kCCAlgorithmAES), k16, d))
            let r = RC4(k16); XCTAssertEqual(r.run(Array(d[..<7])) + r.run(Array(d[7...])), commonCrypt(CCAlgorithm(kCCAlgorithmRC4), k16, d))
        }
        XCTAssertNotEqual(random(32), random(32)); XCTAssertEqual(random(0), [])
    }

    // MARK: VNC
    /// 1x1 desktop, then the server grows it: the request already sent named the old size.
    func testVNCAsksForTheWholeScreenAfterAResize() throws {
        let t = RemoteTests(), c = try t.desktop()
        try feed(c, [0, 0, 0, 1, 0, 0, 0, 0, 0, 16, 0, 12, 0xFF, 0xFF, 0xFF, 0x21])
        XCTAssertEqual(c.fb.width, 16); XCTAssertEqual(c.takeOutput().suffix(10), [3, 0, 0, 0, 0, 0, 0, 16, 0, 12], "a full request at the new size")
        c.setPaused(true); try feed(c, [0, 0, 0, 1, 0, 0, 0, 0, 0, 8, 0, 8, 0xFF, 0xFF, 0xFF, 0x21]); XCTAssertEqual(c.takeOutput(), [], "a hidden tab asks for nothing")
        c.setPaused(false); XCTAssertEqual(c.takeOutput(), [3, 0, 0, 0, 0, 0, 0, 8, 0, 8], "all of it: nothing of the new screen has been seen")
        // Hidden and shown while an update with a resize is still coming in: the whole screen is still asked for at its end.
        try feed(c, [0, 0, 0, 2, 0, 0, 0, 0, 0, 32, 0, 16, 0xFF, 0xFF, 0xFF, 0x21]); _ = c.takeOutput(); c.setPaused(true); c.setPaused(false)
        try feed(c, [0, 0, 0, 0, 0, 1, 0, 1, 0, 0, 0, 0, 1, 2, 3, 4]); XCTAssertEqual(c.takeOutput().suffix(10), [3, 0, 0, 0, 0, 0, 0, 32, 0, 16])
    }
    /// Lengths a server announces are judged before the bytes are waited for, or it fills the memory.
    func testVNCHugeLengthsAreRefusedAtOnce() throws {
        let hello = RemoteTests.hello
        XCTAssertThrowsError(try feed(RFBClient(), hello + [0, 0xFF, 0xFF, 0xFF, 0xFF]))
        XCTAssertThrowsError(try feed(RFBClient(), hello + [1, 1, 0, 0, 0, 0, 0, 8, 0, 4] + [UInt8](repeating: 0, count: 16) + [0x7F, 0, 0, 0]))
        XCTAssertThrowsError(try feed(try RemoteTests().desktop(), [0, 0, 0, 1, 0, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0]), "raw larger than the screen")
        XCTAssertThrowsError(try feed(try RemoteTests().desktop(), [0, 0, 0, 1, 0, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 16, 0x10, 0, 0, 0]), "ZRLE larger than the screen")
    }
    func testVNCOversizedClipboardPassesByAndTheSessionGoesOn() throws {
        let c = try RemoteTests().desktop(); var got: [String] = []; c.onClipboard = { got.append($0) }
        try feed(c, [3, 0, 0, 0, 0, 0, 0, 1, 90]); XCTAssertEqual(got, [], "held before the user did anything"); c.key(.shift, down: true)
        let n = 17 << 20; try feed(c, [3, 0, 0, 0, UInt8(n >> 24), UInt8(n >> 16 & 255), UInt8(n >> 8 & 255), UInt8(n & 255)])
        for _ in 0..<17 { try feed(c, [UInt8](repeating: 65, count: 1 << 20)) }
        try feed(c, [3, 0, 0, 0, 0, 0, 0, 2, 104, 105]); XCTAssertEqual(got, ["hi"])
    }

    // MARK: RDP
    func testRDPOversizedClipboardPassesByAndTheSessionGoesOn() throws {
        let c = try RemoteTests().session(); func part(_ flags: UInt8, _ b: [UInt8]) throws {
            let p = [0, 0, 0, 0x40, flags, 0, 0, 0] + b, n = p.count + 15
            try feed(c, [3, 0, UInt8(n >> 8), UInt8(n & 255), 2, 0xF0, 0x80, 0x68, 0, 1, 3, 0xEC, 0x70, 0x80, UInt8(p.count)] + p)
        }
        try part(1, [5, 0, 1, 0]); try part(0, [1, 2, 3]); try part(2, [4]); XCTAssertTrue(c.ready)
        try RemoteTests().clip(c, 1, 0, []); XCTAssertFalse(c.takeOutput().isEmpty, "the channel still works")
        func small(_ flags: UInt8, _ total: UInt8) throws { try feed(c, [3, 0, 0, 24, 2, 0xF0, 0x80, 0x68, 0, 1, 3, 0xEC, 0x70, 0x80, 9, 100, 0, 0, total, flags, 0, 0, 0, 1]) }
        try small(1, 0); XCTAssertThrowsError(try small(0, 0x40), "a later piece may not raise the total")
    }
    /// What is typed after a paste waits for it, and a server that never answers does not swallow the paste.
    func testRDPPasteHoldsTheTypingBehindIt() throws {
        let t = RemoteTests(), c = try t.session(); try t.clip(c, 1, 0, []); var pasted = 0
        XCTAssertFalse(c.holdsTyping); XCTAssertTrue(c.offerClipboard("x") { pasted += 1 }); XCTAssertTrue(c.holdsTyping); XCTAssertEqual(pasted, 0)
        c.stopHolding(); XCTAssertEqual(pasted, 1); XCTAssertFalse(c.holdsTyping)
        XCTAssertTrue(c.offerClipboard("y") { pasted += 1 }); try t.clip(c, 3, 1, []); XCTAssertEqual(pasted, 2); XCTAssertFalse(c.holdsTyping)
    }
    /// One request the far end never answers must not end copying for the session.
    func testRDPALostClipboardAnswerIsForgotten() throws {
        let t = RemoteTests(), c = try t.session(); var got: [String] = [], now = 100.0; c.clock = { now }; c.onClipboard = { got.append($0) }
        let list: [UInt8] = [13, 0, 0, 0] + [UInt8](repeating: 0, count: 32); try t.clip(c, 1, 0, []); c.pointer(x: 1, y: 1, buttons: 1)
        try t.clip(c, 2, 0, list); now += 1; try t.clip(c, 2, 0, list); try t.clip(c, 5, 1, [65, 0, 0, 0]); XCTAssertEqual(got, [], "that may be the older copy")
        now += 11; try t.clip(c, 2, 0, list); try t.clip(c, 5, 1, [66, 0, 0, 0]); XCTAssertEqual(got, ["B"])
        // One lost, and the user keeps copying: the copies in between do not start the ten seconds again.
        try t.clip(c, 2, 0, list); for i in 0..<4 { now += 3; try t.clip(c, 2, 0, list); try t.clip(c, 5, 1, [UInt8(67 + i), 0, 0, 0]) }; XCTAssertEqual(got, ["B", "F"])
    }
    /// Another program over there holds the clipboard: offered once more, then the chord is not sent.
    func testRDPPasteTheFarEndRefuses() throws {
        let t = RemoteTests(), c = try t.session(); try t.clip(c, 1, 0, []); var pasted = 0, refused = 0; c.onPasteRefused = { refused += 1 }; _ = c.takeOutput()
        XCTAssertTrue(c.offerClipboard("x") { pasted += 1 }); try t.clip(c, 3, 2, []); XCTAssertEqual(t.clips(all(c)).map(\.0), [2, 2]); XCTAssertEqual(pasted, 0); XCTAssertTrue(c.holdsTyping)
        try t.clip(c, 3, 2, []); XCTAssertEqual(pasted, 0); XCTAssertEqual(refused, 1); XCTAssertFalse(c.holdsTyping); XCTAssertFalse(c.holdsOurText)
        XCTAssertTrue(c.offerClipboard("y") { pasted += 1 }); try t.clip(c, 3, 2, []); try t.clip(c, 3, 1, []); XCTAssertEqual(pasted, 1); XCTAssertEqual(refused, 1); XCTAssertTrue(c.holdsOurText)
        try t.clip(c, 2, 0, []); XCTAssertFalse(c.holdsOurText, "it copied something of its own")
        let off = try t.session(); XCTAssertTrue(off.offerClipboard("x") {}); XCTAssertFalse(off.holdsOurText, "no clipboard channel")
        let v = try t.desktop(); XCTAssertTrue(v.offerClipboard("x") {}); XCTAssertTrue(v.holdsOurText); try feed(v, [3, 0, 0, 0, 0, 0, 0, 1, 65]); XCTAssertFalse(v.holdsOurText)
        let w = try t.desktop(); XCTAssertFalse(w.offerClipboard("ไทย") {}); XCTAssertFalse(w.holdsOurText)
    }
    func all(_ c: RemoteEngine) -> [UInt8] { var o: [UInt8] = []; while true { let n = c.takeOutput(); if n.isEmpty { return o }; o += n } }
    /// Shown again between a deactivation and the new session: the server still thinks the tab is hidden.
    func testRDPShownDuringAReactivation() throws {
        let c = try RemoteTests().session(); func io(_ b: [UInt8]) throws { try feed(c, [3, 0, 0, UInt8(b.count + 15), 2, 0xF0, 0x80, 0x68, 0, 1, 3, 0xEB, 0x70, 0x80, UInt8(b.count)] + b) }
        c.setPaused(true); try io([6, 0, 0x16, 0, 0xEA, 3]); c.setPaused(false); _ = all(c)
        try io([26, 0, 0x17, 0, 0xEA, 3, 1, 0, 0, 0, 0, 1, 12, 0, 40, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]); XCTAssertTrue(c.ready); XCTAssertTrue(all(c).contains(35), "Suppress Output, off")
    }
    /// A tab hidden while it was still connecting must not stream unseen once it is up.
    func testRDPHiddenBeforeReadyStaysPaused() throws {
        let c = try RemoteTests().session(); func io(_ b: [UInt8]) throws { try feed(c, [3, 0, 0, UInt8(b.count + 15), 2, 0xF0, 0x80, 0x68, 0, 1, 3, 0xEB, 0x70, 0x80, UInt8(b.count)] + b) }
        try io([6, 0, 0x16, 0, 0xEA, 3]); XCTAssertFalse(c.ready); c.setPaused(true); _ = c.takeOutput()
        try io([26, 0, 0x17, 0, 0xEA, 3, 1, 0, 0, 0, 0, 1, 12, 0, 40, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]); XCTAssertTrue(c.ready)
        XCTAssertTrue(c.takeOutput().prefix(60).contains(35), "Suppress Output goes out")
    }
    /// Vectors made by hand from the document: 16 bpp, 4 x 2, bottom row first.
    func testInterleavedBitmaps() throws {
        var px: [UInt32] = []; func run(_ b: [UInt8], _ bpp: Int = 16, w: Int = 4, raw: Bool = false) throws -> [UInt32] {
            let fb = Framebuffer(width: w, height: 2); try Interleaved.decode(b, 0, b.count, w: w, h: 2, bpp: bpp, compressed: !raw, visible: Rect(0, 0, w, 2), into: fb, scratch: &px); return (0..<w * 2).map { fb.px[$0] & 0xFFFFFF }
        }
        let k: UInt32 = 0, r: UInt32 = 0xFF0000, b: UInt32 = 0xFF, W: UInt32 = 0xFFFFFF
        XCTAssertEqual(try run([0x64, 0x00, 0xF8, 0x04]), [r, r, r, r, r, r, r, r], "a colour run, then the row above")
        XCTAssertEqual(try run([0x02, 0x02, 0x04]), [k, k, W, k, k, k, W, k], "two background runs: one foreground pixel between")
        XCTAssertEqual(try run([0xC4, 0x1F, 0x00, 0x24]), [k, k, k, k, b, b, b, b], "a new foreground, then XOR with the row above")
        XCTAssertEqual(try run([0xE2, 0x00, 0xF8, 0x1F, 0x00, 0x84, 0x1F, 0, 0, 0xF8, 0x1F, 0, 0, 0xF8]), [b, r, b, r, r, b, r, b], "dithered, then colours as they are")
        XCTAssertEqual(try run([0xF9]), [k, k, k, k, W, W, k, k]); XCTAssertEqual(try run([0x41, 0xA5]), [k, W, k, W, W, k, W, k])
        XCTAssertEqual(try run([0xFD, 0xFE, 0xFD, 0xFE, 0xF0, 4, 0]), [W, k, W, k, W, k, W, k])
        XCTAssertEqual(try run([1, 2, 3, 4, 5, 6, 0, 0, 7, 8, 9, 10, 11, 12, 0, 0], 24, w: 2, raw: true), [0x090807, 0x0C0B0A, 0x030201, 0x060504], "raw rows end on four bytes")
        XCTAssertEqual(try run([0x68, 0x00, 0x7C], 15), Array(repeating: r, count: 8))
        // Every long form, 40 x 2: a wrong constant ends early or runs past the end.
        let c16: [UInt8] = [0x00, 0xF8], m10 = [UInt8](repeating: 0xFF, count: 10), px80 = (0..<80).flatMap { _ in c16 }
        var forms: [([UInt8], UInt32)] = []; func form(_ head: [UInt8], _ tail: [UInt8], _ want: UInt32) { forms.append((head + tail, want)) }
        form([0x00, 48], [], k); form([0x20, 48], [], W); form([0x40, 79], m10, W); form([0x60, 48], c16, r); form([0x80, 48], px80, r)
        form([0xC0, 64], c16, r); form([0xD0, 79], c16 + m10, r); form([0xE0, 24], c16 + c16, r)
        form([0xF0, 80, 0], [], k); form([0xF1, 80, 0], [], W); form([0xF2, 80, 0], m10, W); form([0xF3, 80, 0], c16, r); form([0xF4, 80, 0], px80, r)
        form([0xF6, 80, 0], c16, r); form([0xF7, 80, 0], c16 + m10, r); form([0xF8, 40, 0], c16 + c16, r)
        // The document asks once per order whether it is in the first row: a run that starts there is not XORed further up.
        for (code, want) in forms { XCTAssertEqual(try run(code, w: 40), [UInt32](repeating: want, count: 80), "code \(code[0])") }
        for bad in [[0x64, 0], [0x69, 0, 0], [0xA1], [0xF5, 1, 0], [0x04], [0xF3, 0xFF, 0xFF, 1, 1], []] as [[UInt8]] { XCTAssertThrowsError(try run(bad), "\(bad)") }
        for _ in 0..<20_000 { let n = Int.random(in: 0...24); _ = try? run(random(n), [15, 16, 24].randomElement()!) }
    }
    func testOldCredSSPIsRefusedBeforeAnythingIsSigned() {
        let ssp = CredSSP(NTLM(user: "u", password: "p", domain: "", host: "h"), publicKey: [1])
        var ch = Out(Array("NTLMSSP\0".utf8)); ch.le32(2); ch.zero(8); ch.le32(0xE28A_8235); ch.zero(16); ch.le16(0); ch.le16(0); ch.le32(48)
        let m = der(0x30, der(0xA0, der(2, [2])) + der(0xA1, der(0x30, der(0x30, der(0xA0, der(4, ch.b))))))
        XCTAssertThrowsError(try ssp.receive(m)) { XCTAssertTrue("\($0)".contains("security update"), "\($0)") }
        XCTAssertEqual(NTLM.upper("groß.é"), "GROß.É")
    }
    /// The real server took a VNC password; one that now wants the Mac login must not get the saved one.
    func testSavedLoginDoesNotFollowADowngrade() throws {
        let head: [UInt8] = RemoteTests.hello + [1, 30, 0, 2, 0, 128] + [UInt8](repeating: 0xFB, count: 128) + [UInt8](repeating: 7, count: 128)
        let c = RFBClient(user: "u", password: "p", trustsMacLogin: false); _ = c.takeOutput(); try feed(c, head)
        XCTAssertEqual(c.wantsLogin, .userAndPassword); XCTAssertEqual(c.takeOutput().count, 13, "version and choice, nothing more")
        let k = RFBClient(user: "u", password: "p"); try feed(k, head); XCTAssertNil(k.wantsLogin); XCTAssertTrue(k.usedMacLogin)
    }
    func testAStoppedEngineLeavesTheRest() throws {
        let c = try RemoteTests().desktop(); var asked = 0; c.shouldStop = { asked += 1; return asked > 3 }
        try feed(c, [UInt8](repeating: 2, count: 1000)); XCTAssertEqual(asked, 4, "asked before each message, and no more after the no")
        // RDP: between two messages, and between the rectangles of one.
        let r = try RemoteTests().session(), px = [UInt8](repeating: 9, count: 16)
        func rect(_ w: UInt8, _ hi: UInt8 = 0) -> [UInt8] { let h: [UInt8] = [0, 0, 0, 0, 1, 0, 1, 0, w, hi, 2, 0, 32, 0, 0, 4, 16, 0]; return h + px }
        func update(_ rects: [[UInt8]]) -> [UInt8] {
            let head: [UInt8] = [1, 0, UInt8(rects.count), 0], d: [UInt8] = head + rects.joined(), n = d.count + 6
            let pdu: [UInt8] = [0, 0x80 | UInt8(n >> 8), UInt8(n & 255), 1, UInt8(d.count & 255), UInt8(d.count >> 8)]; return pdu + d
        }
        try feed(r, update([rect(2), rect(2)])); XCTAssertEqual(r.codecs["raw"], 2)
        asked = 0; r.shouldStop = { asked += 1; return asked > 2 }; try feed(r, update([rect(2), rect(2), rect(2)])); XCTAssertEqual(r.codecs["raw"], 3)
        asked = 5; try feed(r, update([rect(2)])); XCTAssertEqual(r.codecs["raw"], 3); r.shouldStop = nil
        let wide = try RemoteTests().session(); XCTAssertThrowsError(try feed(wide, update([rect(0, 2)]))) { XCTAssertTrue("\($0)".contains("larger than the screen"), "\($0)") }
    }
    /// The link is what tells the engine.
    func testClosingALinkStopsItsEngine() {
        let c = RFBClient(), l = RemoteLink(host: "127.0.0.1", port: RemoteTests().server { _ in sleep(1) }, engine: c); l.start()
        let ask = c.shouldStop; XCTAssertEqual(ask?(), false); l.stop(); XCTAssertEqual(ask?(), true)
    }
    func testNothingInClearCountsAsTLS() throws {
        let c = RDPClient(.init(host: "h", user: "", password: nil, width: 64, height: 64))
        XCTAssertThrowsError(try feed(c, [3, 0, 0, 19, 14, 0xD0, 0, 0, 0x12, 0x34, 0, 2, 0, 8, 0, 2, 0, 0, 0] + [3, 0, 0, 8, 2, 0xF0, 0x80, 1]))
    }
    /// A Font Map while the login card is up must not open the desktop.
    func testRDPSessionMessagesBeforeLoginDoNothing() throws {
        let c = RDPClient(.init(host: "h", user: "", password: nil, width: 64, height: 64))
        try feed(c, [3, 0, 0, 19, 14, 0xD0, 0, 0, 0x12, 0x34, 0, 2, 0, 8, 0, 2, 0, 0, 0]); c.tlsReady(publicKey: [1])
        let b: [UInt8] = [26, 0, 0x17, 0, 0xEA, 3, 1, 0, 0, 0, 0, 1, 12, 0, 40, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        try feed(c, [3, 0, 0, UInt8(b.count + 15), 2, 0xF0, 0x80, 0x68, 0, 1, 3, 0xEB, 0x70, 0x80, UInt8(b.count)] + b); XCTAssertFalse(c.ready); XCTAssertNotNil(c.wantsLogin)
    }
    func testRDPClipboardAnswersDoNotPileUp() throws {
        let t = RemoteTests(), c = try t.session(); try t.clip(c, 1, 0, []); XCTAssertTrue(c.offerClipboard(String(repeating: "x", count: 1 << 19)) {}); try t.clip(c, 3, 1, []); _ = c.takeOutput()
        func all() -> Int { var n = c.takeOutput().count; while c.hasMore { c.topUp(); n += c.takeOutput().count }; return n }
        for _ in 0..<50 { try t.clip(c, 4, 0, [13, 0, 0, 0]) }; XCTAssertLessThan(all(), 2 << 20)
        try t.clip(c, 4, 0, [13, 0, 0, 0]); XCTAssertGreaterThan(all(), 1 << 20, "and the next one is answered")
    }
    func testAFloodWhileTheUserIsAskedEndsIt() throws {
        let c = RFBClient(); try feed(c, RemoteTests.hello + [1, 2] + [UInt8](repeating: 1, count: 16)); XCTAssertEqual(c.wantsLogin, .password)
        try feed(c, [UInt8](repeating: 0, count: 1000)); XCTAssertThrowsError(try feed(c, [UInt8](repeating: 0, count: 2 << 20)))
    }
    /// A file copied over there is announced too, and an answer older than our paste is not taken.
    func testRDPCopiesOfAnyKindAreAnnounced() throws {
        let t = RemoteTests(), c = try t.session(); var copies = 0, got: [String] = []; c.onCopied = { copies += 1 }; c.onClipboard = { got.append($0) }
        try t.clip(c, 7, 0, [1, 0, 0, 0, 1, 0, 12, 0, 2, 0, 0, 0, 2, 0, 0, 0]); try t.clip(c, 1, 0, []); _ = c.takeOutput()
        try t.clip(c, 2, 0, [13, 0, 0, 0, 0, 0]); XCTAssertEqual(copies, 0, "held before the user did anything"); XCTAssertEqual(t.clips(c.takeOutput()).map(\.0), [3])
        c.key(.control, down: false); _ = c.takeOutput()
        try t.clip(c, 2, 0, [8, 0, 0, 0, 0, 0]); XCTAssertEqual(copies, 1); XCTAssertEqual(t.clips(c.takeOutput()).map(\.0), [3], "nothing to fetch")
        try t.clip(c, 2, 0, [13, 0, 0, 0, 0, 0]); XCTAssertEqual(copies, 2)
        XCTAssertTrue(c.offerClipboard("B") {}); try t.clip(c, 3, 1, []); try t.clip(c, 5, 1, utf16("A") + [0, 0]); XCTAssertEqual(got, [])
        for _ in 0..<2 { try t.clip(c, 2, 0, [13, 0, 0, 0, 0, 0]) }
        try t.clip(c, 5, 1, utf16("old") + [0, 0]); try t.clip(c, 5, 1, utf16("new") + [0, 0]); XCTAssertEqual(got, ["new"], "two copies in a row: the last one counts")
    }
    func testVNCManySizesInOneUpdateAreRefused() throws {
        func size(_ n: UInt8) -> [UInt8] { [0, 0, 0, 0, 0, n, 0, 9, 0xFF, 0xFF, 0xFF, 0x21] }
        XCTAssertThrowsError(try feed(try RemoteTests().desktop(), [0, 0, 0, 50] + (1...50).flatMap { size($0) }))
        XCTAssertNoThrow(try feed(try RemoteTests().desktop(), [0, 0, 0, 50] + (1...50).flatMap { _ in size(3) }), "the same size again is no work")
    }
    func testWrongPasswordIsAskedAgainWhateverCodeSaysIt() {
        for (code, again) in [(0xC000006D, true), (0xC000006A, true), (0xC0000064, true), (0x8009_030C, true), (0xC0000234, false), (0xC0000072, false)] as [(UInt32, Bool)] {
            let ssp = CredSSP(NTLM(user: "u", password: "p", domain: "", host: "h"), publicKey: [1])
            let m = der(0x30, der(0xA0, der(2, [6])) + der(0xA4, der(2, [0] + (0..<4).map { UInt8(code >> (24 - 8 * UInt32($0)) & 255) })))
            XCTAssertThrowsError(try ssp.receive(m)) { XCTAssertEqual(($0 as? RemoteError)?.refused, again, String(code, radix: 16)) }
        }
    }

    // MARK: fuzz — nothing a server sends may trap; run with --sanitize=address too
    func testMutatedSessionsNeverTrap() throws {
        var g = SystemRandomNumberGenerator()
        let t = RemoteTests(); var rdp = try t.session(), vnc = try t.desktop(); rdp.onClipboard = { _ in }; rdp.key(.shift, down: true)
        func tpkt(_ ch: UInt8, _ b: [UInt8]) -> [UInt8] { let n = b.count + 15; return [3, 0, UInt8(n >> 8), UInt8(n & 255), 2, 0xF0, 0x80, 0x68, 0, 1, 3, ch, 0x70, 0x80 | UInt8(b.count >> 8), UInt8(b.count & 255)] + b }
        func bitmap(_ flags: UInt8, _ px: [UInt8]) -> [UInt8] {
            let d: [UInt8] = [1, 0, 1, 0, 2, 0, 2, 0, 9, 0, 9, 0, 8, 0, 8, 0, 32, 0, flags, 4, UInt8(px.count & 255), UInt8(px.count >> 8)] + px, n = d.count + 6
            return [0, 0x80 | UInt8(n >> 8), UInt8(n & 255), 1, UInt8(d.count & 255), UInt8(d.count >> 8)] + d
        }
        let seeds: [[UInt8]] = [bitmap(0, [UInt8](repeating: 9, count: 256)), bitmap(1, [0x20] + [UInt8](repeating: 7, count: 192)), bitmap(1, [0x30] + [UInt8](repeating: 0x71, count: 80)), bitmap(1, [0x2B] + [UInt8](repeating: 3, count: 96)),
            tpkt(0xEC, [14, 0, 0, 0, 3, 0, 0, 0, 2, 0, 0, 0, 6, 0, 0, 0, 13, 0, 0, 0, 0, 0]), tpkt(0xEC, [12, 0, 0, 0, 3, 0, 0, 0, 5, 0, 1, 0, 4, 0, 0, 0, 65, 0, 0, 0]),
            tpkt(0xEC, [32, 0, 0, 0, 3, 0, 0, 0, 8, 0, 0, 0, 24, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 9, 0, 0, 0]), tpkt(0xEC, [36, 0, 0, 0, 3, 0, 0, 0, 8, 0, 0, 0, 28, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 9, 0, 0, 0, 1, 0, 0, 0]),
            tpkt(0xEC, [12, 0, 0, 0, 3, 0, 0, 0, 10, 0, 0, 0, 4, 0, 0, 0, 1, 0, 0, 0]), tpkt(0xEC, [12, 0, 0, 0, 3, 0, 0, 0, 11, 0, 0, 0, 4, 0, 0, 0, 1, 0, 0, 0]), tpkt(0xEC, [12, 0, 0, 0, 3, 0, 0, 0, 4, 0, 0, 0, 4, 0, 0, 0, 0xBC, 0xC0, 0, 0]),
            tpkt(0xEB, [22, 0, 0x11, 0, 0xEA, 3, 1, 0, 0, 0, 4, 0, 4, 0, 1, 2, 3, 4, 0, 0, 0, 0]), tpkt(0xEB, [26, 0, 0x17, 0, 0xEA, 3, 1, 0, 0, 0, 0, 1, 12, 0, 47, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])]
        XCTAssertNoThrow(try seeds[..<2].forEach { try feed(rdp, $0) }); XCTAssertFalse(rdp.takeDirty().isEmpty)
        let vseeds: [[UInt8]] = [[0, 0, 0, 1, 0, 1, 0, 1, 0, 4, 0, 2, 0, 0, 0, 0] + [UInt8](repeating: 5, count: 32), [0, 0, 0, 1, 0, 0, 0, 0, 0, 4, 0, 2, 0, 0, 0, 1, 0, 2, 0, 2],
            RFBTests().zrle(0, 0, 8, 4, [128, 1, 2, 3, 31]), RFBTests().zrle(0, 0, 8, 4, [2, 1, 2, 3, 4, 5, 6, 0xAA, 0xAA, 0xAA, 0xAA]), [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0], [3, 0, 0, 0, 0, 0, 0, 2, 104, 105]]
        func ready(_ c: RDPClient) throws { try t.clip(c, 7, 0, FilesTests.can); try t.clip(c, 1, 0, []); c.onRead = { [unowned c] r in c.answer(r, r.load()) } }
        let files = FileOffer([.init(name: "f", size: 40, folder: false, written: 0), .init(name: "d", size: 0, folder: true, written: 0)]) { i, at, n in precondition(i == 0 && at >= 0 && n > 0 && at + n <= 40); return [UInt8](repeating: 1, count: n) }!
        try ready(rdp); XCTAssertTrue(rdp.offerFiles(files, text: nil) {})
        for k in 0..<40_000 {
            if k % 8 == 0 { _ = rdp.offerFiles(files, text: nil) {} }
            func bend(_ s: [UInt8]) -> [UInt8] { var s = s; for _ in 0..<Int.random(in: 1...4, using: &g) { s[Int.random(in: 0..<s.count, using: &g)] = [0, 1, 0x7F, 0x80, 0xFF, UInt8.random(in: 0...255, using: &g)].randomElement(using: &g)! }; return s }
            do { try feed(rdp, bend(seeds.randomElement(using: &g)!)) } catch { rdp = try t.session(); try ready(rdp); rdp.onClipboard = { _ in }; rdp.key(.shift, down: true) }
            do { try feed(vnc, bend(vseeds.randomElement(using: &g)!)) } catch { vnc = try t.desktop(); vnc.key(.shift, down: true) }
            rdp.topUp(); _ = rdp.takeOutput(); _ = vnc.takeOutput(); _ = rdp.takeDirty(); _ = vnc.takeDirty()
        }
    }
    func testMutatedCertificatesNeverTrap() throws {
        // A made-up certificate of the right shape around a real key.
        var err: Unmanaged<CFError>?; let k = SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as CFDictionary, &err)!, pub = Array(SecKeyCopyExternalRepresentation(SecKeyCopyPublicKey(k)!, nil)! as Data)
        let alg = der(0x30, der(6, [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 1, 1, 1]) + [5, 0]), seq = der(0x30, [])
        let cert = der(0x30, der(0x30, der(0xA0, der(2, [2])) + der(2, [1]) + seq + seq + seq + seq + der(0x30, alg + der(3, [0] + pub))) + seq + der(3, [0]))
        let (n, e) = try rsaKey(certificate: cert); XCTAssertEqual(e, [1, 0, 1]); XCTAssertEqual(der(0x30, der(2, n) + der(2, e)), pub)
        for _ in 0..<20_000 { var c = cert; for _ in 0..<3 { c[Int.random(in: 0..<60)] = .random(in: 0...255) }; _ = try? rsaKey(certificate: c); _ = try? rsaKey(certificate: Array(c.prefix(.random(in: 0..<c.count)))) }
    }

    // MARK: link
    func testASilentServerIsGivenUpButAPersonIsNot() {
        let t = RemoteTests(), ended = expectation(description: "gave up"), waited = expectation(description: "still asking"); waited.isInverted = true
        let a = RemoteLink(host: "127.0.0.1", port: t.server { _ in sleep(3) }, engine: RFBClient()); a.patience = 300
        a.onEvent = { if case .ended(let why, false) = $0, why.contains("no answer") { ended.fulfill() } }; a.start(); wait(for: [ended], timeout: 3)
        let b = RemoteLink(host: "127.0.0.1", port: t.server { s in write(s, RemoteTests.hello + [1, 2] + [UInt8](repeating: 1, count: 16), 30); sleep(3) }, engine: RFBClient()); b.patience = 300
        b.onEvent = { if case .ended = $0 { waited.fulfill() } }; b.start(); wait(for: [waited], timeout: 1.2); b.stop()
        // Answered long after `patience`: the server gets its time from then on.
        let up = expectation(description: "up"), port = t.server { s in
            var buf = [UInt8](repeating: 0, count: 64); write(s, RemoteTests.hello + [1, 2] + [UInt8](repeating: 1, count: 16), 30); var n = 0; while n < 29 { let r = read(s, &buf, 64); if r <= 0 { return }; n += r }
            usleep(50_000); write(s, [0, 0, 0, 0, 0, 8, 0, 4] + [UInt8](repeating: 0, count: 20), 28); sleep(1)
        }
        let c = RemoteLink(host: "127.0.0.1", port: port, engine: RFBClient()); c.patience = 300
        c.onEvent = { [unowned c] e in
            if case .login = e { DispatchQueue.global().asyncAfter(deadline: .now() + 0.7) { c.login(user: "", password: "x") } }
            if case .ready = e { up.fulfill() }
        }
        c.start(); wait(for: [up], timeout: 5); c.stop()
    }

    /// A server without a password that declines is no wrong password: nothing to ask, its reason is what to show.
    func testADeclineWithoutAPassword() throws {
        for (why, shown) in [("not now", "not now"), ("", "the server refused the connection")] {
            let c = RFBClient(password: "saved")
            XCTAssertThrowsError(try feed(c, RemoteTests.hello + [1, 1, 0, 0, 0, 1, 0, 0, 0, UInt8(why.utf8.count)] + Array(why.utf8))) { let e = $0 as? RemoteError; XCTAssertEqual(e?.description, shown); XCTAssertEqual(e?.refused, false) }
            XCTAssertFalse(c.loginSent); XCTAssertFalse(c.loginRefused)
        }
        let c = RFBClient(password: "x"), why = Array("too many tries".utf8)
        try feed(c, RemoteTests.hello + [1, 2] + [UInt8](repeating: 1, count: 16)); XCTAssertThrowsError(try feed(c, [0, 0, 0, 1, 0, 0, 0, UInt8(why.count)] + why)) { let e = $0 as? RemoteError; XCTAssertEqual(e?.description, "too many tries"); XCTAssertEqual(e?.refused, true) }
    }

    /// Closed while still dialling: the link's thread outlives the tab, and what the tab gave it (a view) must go on main.
    func testItsLastEventGoesOnMain() {
        final class Probe: @unchecked Sendable { let done: XCTestExpectation; init(_ d: XCTestExpectation) { done = d }; deinit { if Thread.isMainThread { done.fulfill() } else { XCTFail("released on the link's thread") } } }
        let t = RemoteTests()
        for _ in 0..<20 {
            let gone = expectation(description: "gone"); do { let p = Probe(gone), l = RemoteLink(host: "127.0.0.1", port: t.server { _ in usleep(20_000) }, engine: RFBClient()); l.onEvent = { _ in _ = p }; l.start(); l.stop() }
            wait(for: [gone], timeout: 5)
        }
    }

    /// "No", and the connection closed before the reason: a refusal, or the user is never asked for another password.
    func testARefusalWithoutItsReason() {
        let t = RemoteTests(), said = expectation(description: "refused"), port = t.server { s in
            var b = [UInt8](repeating: 0, count: 64), n = 0; write(s, RemoteTests.hello + [1, 2] + [UInt8](repeating: 1, count: 16), 30); while n < 29 { let r = read(s, &b, 64); if r <= 0 { return }; n += r }
            write(s, [0, 0, 0, 1] as [UInt8], 4)
        }
        let l = RemoteLink(host: "127.0.0.1", port: port, engine: RFBClient(password: "x")); l.onEvent = { if case .ended(_, true) = $0 { said.fulfill() } }; l.start(); wait(for: [said], timeout: 5); XCTAssertTrue(l.engine.loginSent)
        // The same with the line left open: silence after a "no" is still a "no".
        let mute = expectation(description: "refused in silence"), q = t.server { s in
            var b = [UInt8](repeating: 0, count: 64), n = 0; write(s, RemoteTests.hello + [1, 2] + [UInt8](repeating: 1, count: 16), 30); while n < 29 { let r = read(s, &b, 64); if r <= 0 { return }; n += r }
            write(s, [0, 0, 0, 1] as [UInt8], 4); sleep(5)
        }
        let o = RemoteLink(host: "127.0.0.1", port: q, engine: RFBClient(password: "x")); XCTAssertFalse(o.gaveLogin); o.patience = 1500; o.onEvent = { if case .ended(_, true) = $0 { mute.fulfill() } }; o.start(); wait(for: [mute], timeout: 10); XCTAssertTrue(o.gaveLogin)
        let c = RFBClient(); XCTAssertFalse(c.loginSent); XCTAssertNoThrow(try feed(c, RemoteTests.hello + [1, 2] + [UInt8](repeating: 1, count: 16))); XCTAssertFalse(c.loginSent); c.login(user: "", password: "p"); XCTAssertTrue(c.loginSent)
    }

    /// The quick run copies against the rule as the document states it.
    func testPlanarRunsMatchTheDefinition() throws {
        let w = 40, h = 9, fb = Framebuffer(width: w, height: h); var scratch: [UInt8] = []
        for _ in 0..<2000 {
            var data: [UInt8] = [0x30], planes: [[UInt8]] = []
            for _ in 0..<3 {
                var o = [UInt8](repeating: 0, count: w * h)
                for y in 0..<h {
                    var x = 0, last = 0
                    while x < w {
                        let raw = Int.random(in: 0...min(15, w - x)), rest = w - x - raw; var run = Int.random(in: 0...min(47, rest)); if run < 3 { run = 0 }
                        if raw == 0, run == 0 { continue }
                        if run >= 16, raw > 0 { continue }
                        data.append(run >= 32 ? UInt8((run - 32) << 4 | 2) : run >= 16 ? UInt8((run - 16) << 4 | 1) : UInt8(raw << 4 | run))
                        for _ in 0..<raw { let v = Int([0, 1, 254, 255, .random(in: 0...255)].randomElement()!); data.append(UInt8(v)); last = y == 0 ? v : v & 1 != 0 ? -((v + 1) >> 1) : v >> 1; o[y * w + x] = UInt8(truncatingIfNeeded: (y == 0 ? 0 : Int(o[(y - 1) * w + x])) + last); x += 1 }
                        for _ in 0..<run { o[y * w + x] = UInt8(truncatingIfNeeded: (y == 0 ? 0 : Int(o[(y - 1) * w + x])) + last); x += 1 }
                    }
                }
                planes.append(o)
            }
            try Planar.decode(data, 0, data.count, w: w, h: h, visible: Rect(0, 0, w, h), into: fb, scratch: &scratch)
            for i in 0..<w * h { let j = (h - 1 - i / w) * w + i % w; guard fb.px[i] == 0xFF00_0000 | UInt32(planes[0][j]) << 16 | UInt32(planes[1][j]) << 8 | UInt32(planes[2][j]) else { return XCTFail("pixel \(i)") } }
        }
    }

    /// Never reads, always asks: the answers must not fill the memory.
    func testAServerThatStopsReadingIsLeft() {
        let ended = expectation(description: "left"), t = RemoteTests()
        let port = t.server { s in write(s, RemoteTests.hello + [1, 1, 0, 0, 0, 0, 0, 8, 0, 4] + [UInt8](repeating: 0, count: 20), 42); sleep(4) }
        let l = RemoteLink(host: "127.0.0.1", port: port, engine: RFBClient()); l.maxQueued = 1 << 20
        l.onEvent = { [unowned l] e in
            if case .ready = e { l.run { _ = $0.offerClipboard(String(repeating: "x", count: 3 << 20)) {}; _ = $0.offerClipboard(String(repeating: "y", count: 3 << 20)) {} } }
            if case .ended(let why, _) = e, why.contains("stopped reading") { ended.fulfill() }
        }
        l.start(); wait(for: [ended], timeout: 4)
    }

    // MARK: speed — a floor far under what a release build does, so only a real slip fails
    func testSpeed() throws {
        #if DEBUG
        throw XCTSkip("release only")
        #else
        let w = 1920, h = 1080, fb = Framebuffer(width: w, height: h); var scratch: [UInt8] = []
        let raw = [UInt8(0x20)] + (0..<(w * h * 3)).map { UInt8(truncatingIfNeeded: $0 &* 31) }
        var t = Date(); for _ in 0..<20 { try Planar.decode(raw, 0, raw.count, w: w, h: h, visible: Rect(0, 0, w, h), into: fb, scratch: &scratch) }
        print("speed: planar raw 1080p \(String(format: "%.2f", Date().timeIntervalSince(t) * 50)) ms")
        let row = [[UInt8]](repeating: [0x4C, 10, 20, 30, 40], count: w / 16).flatMap { $0 }
        let rle = [UInt8(0x30)] + [[UInt8]](repeating: row, count: h * 3).flatMap { $0 }
        t = Date(); for _ in 0..<20 { try Planar.decode(rle, 0, rle.count, w: w, h: h, visible: Rect(0, 0, w, h), into: fb, scratch: &scratch) }
        print("speed: planar RLE 1080p \(String(format: "%.2f", Date().timeIntervalSince(t) * 50)) ms")
        let c = RC4(random(16)), d = random(1 << 20); t = Date(); _ = c.run(d); print("speed: RC4 \(String(format: "%.0f", 1 / Date().timeIntervalSince(t))) MB/s")
        let v = RFBClient(); try feed(v, RemoteTests.hello + [1, 1, 0, 0, 0, 0, 7, 128, 4, 56] + [UInt8](repeating: 0, count: 20))
        let up = [0, 0, 0, 1, 0, 0, 0, 0, 7, 128, 4, 56, 0, 0, 0, 0] + [UInt8](repeating: 9, count: w * h * 4)
        t = Date(); for _ in 0..<20 { for i in stride(from: 0, to: up.count, by: 1 << 18) { try feed(v, Array(up[i..<min(i + 1 << 18, up.count)])) } }
        print("speed: VNC raw 1080p in 256 KB pieces \(String(format: "%.2f", Date().timeIntervalSince(t) * 50)) ms")
        t = Date(); for _ in 0..<20 { for i in stride(from: 0, to: up.count, by: 8192) { try feed(v, Array(up[i..<min(i + 8192, up.count)])) } }
        print("speed: VNC raw 1080p in 8 KB pieces \(String(format: "%.2f", Date().timeIntervalSince(t) * 50)) ms")
        #endif
    }
}

@MainActor final class ViewTests: XCTestCase {
    func desktop() throws -> RFBClient {
        let c = RFBClient(), b = RemoteTests.hello + [1, 1, 0, 0, 0, 0, 0, 8, 0, 4] + [UInt8](repeating: 0, count: 20); try b.withUnsafeBufferPointer { try c.feed($0) }; return c
    }
    func turn(_ s: Double) { RunLoop.main.run(until: Date() + s) }
    /// The link ends while a paint is still due; Try Again must not leave the tab black.
    func testANewLinkPaintsAfterOneThatEndedMidStream() throws {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: .borderless, backing: .buffered, defer: false); w.isReleasedWhenClosed = false
        let v = RemoteDesktopView(frame: NSRect(x: 0, y: 0, width: 300, height: 200)); w.contentView = v
        let a = try desktop(); v.link = RemoteLink(host: "", port: 0, engine: a); v.start(); v.pictureArrived()
        for _ in 0..<100 where v.paints == 0 { turn(0.02) }; XCTAssertEqual(v.paints, 1); XCTAssertEqual(v.desktopSize.width, 8)
        // Both blocks run in one turn, before the display's next tick: the paint is still due when the link goes.
        let b = try desktop(), before = v.paints; v.pictureArrived()
        DispatchQueue.main.async { v.stop(); v.link = RemoteLink(host: "", port: 0, engine: b); v.start(); v.pictureArrived() }
        turn(0.1)
        // The decoder is busy: main does not wait, and the picture comes with a later tick.
        let n = v.paints, one: [UInt8] = [0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0, 1, 0, 0, 0, 0, 1, 2, 3, 4]; try one.withUnsafeBufferPointer { try b.feed($0) }
        b.lock.lock(); v.pictureArrived(); turn(0.06); XCTAssertEqual(v.paints, n); b.lock.unlock()
        v.tick(); XCTAssertEqual(v.paints, n + 1)      // called by hand: a window that is not on screen has no ticks
        XCTAssertGreaterThan(v.paints, before); XCTAssertEqual(v.desktopSize.height, 4)
    }
    /// The pane's size is passed on once it has settled, and not while nobody sees it.
    func testTheViewTellsItsSettledSize() throws {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: .borderless, backing: .buffered, defer: false); w.isReleasedWhenClosed = false
        let v = RemoteDesktopView(frame: NSRect(x: 0, y: 0, width: 300, height: 200)); w.contentView!.addSubview(v); var told: [CGFloat] = []; v.onResize = { told.append(v.bounds.width) }
        v.setFrameSize(NSSize(width: 310, height: 200)); turn(0.4); XCTAssertEqual(told, [], "not connected")
        v.link = RemoteLink(host: "", port: 0, engine: try desktop()); v.start(); turn(0.4); XCTAssertEqual(told, [310])
        for x in 0..<5 { v.setFrameSize(NSSize(width: 400 + x, height: 300)); turn(0.05) }; turn(0.4); XCTAssertEqual(told, [310, 404])
        v.isHidden = true; v.setFrameSize(NSSize(width: 500, height: 300)); turn(0.4); XCTAssertEqual(told.count, 2)
        v.stop(); v.isHidden = false; turn(0.4); XCTAssertEqual(told.count, 2, "ended"); v.start(); turn(0.4); XCTAssertEqual(told.last, 500)
    }
    /// A look at another tab leaves the far end alone; after a longer absence the old picture stays until the new one is whole.
    func testNoBlinkComingBack() throws {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: .borderless, backing: .buffered, defer: false); w.isReleasedWhenClosed = false
        let v = RemoteDesktopView(frame: NSRect(x: 0, y: 0, width: 300, height: 200)), home = w.contentView!; home.addSubview(v)
        let g = GraphicsTests(), c = try RemoteTests().session(dynamic: true); try g.open(c, 7, DynamicChannels.graphics)
        func le(_ v: Int, _ n: Int) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: v >> ($0 * 8)) } }
        func pdu(_ k: Int, _ b: [UInt8]) -> [UInt8] { le(k, 2) + [0, 0] + le(b.count + 8, 4) + b }
        try g.dyn(c, [0x30, 7, 0xE0, 4] + pdu(9, le(1, 2) + le(64, 2) + le(64, 2) + [0x20]) + pdu(15, le(1, 2) + le(0, 2) + le(0, 4) + le(0, 4)))
        var told: [Bool] = [], now = 100.0; v.onPause = { told.append($0); c.setPaused($0) }; v.onScreen = { _ in true }; v.clock = { now }; v.restAfter = 0.3
        v.link = RemoteLink(host: "", port: 0, engine: c)
        func arrived() { v.pictureArrived(); turn(0.03); v.tick() }
        func picture(_ x: UInt8, _ top: Int = 0, _ bottom: Int = 64) throws { try g.dyn(c, [0x30, 7, 0xE0, 4] + pdu(4, le(1, 2) + [x, x, x, 0] + le(1, 2) + le(0, 2) + le(top, 2) + le(64, 2) + le(bottom, 2))); arrived() }
        func shown() -> UInt32 { let s = v.shown!; s.lock(options: .readOnly, seed: nil); defer { s.unlock(options: .readOnly, seed: nil) }; return s.baseAddress.load(as: UInt32.self) & 0xFF }
        func away() { v.isHidden = true; turn(0.5); v.isHidden = false }
        v.start(); try picture(5); XCTAssertEqual(shown(), 5)
        // Away and back at once: nothing is said, and what came meanwhile is there on return.
        v.removeFromSuperview(); try picture(6); home.addSubview(v); XCTAssertEqual(told, []); XCTAssertEqual(shown(), 6); turn(0.5); XCTAssertEqual(told, [], "the timer went with the return")
        // Away for long, and a far end that takes its time: black first, a pause, then piece by piece.
        away(); XCTAssertEqual(told, [true, false]); XCTAssertEqual(shown(), 6); now += 5; v.tick(); XCTAssertEqual(shown(), 6)
        try picture(0); now += 0.5; v.tick(); XCTAssertEqual(shown(), 6, "quiet, but only black so far")
        try picture(7); XCTAssertEqual(shown(), 6, "a first piece"); now += 0.1; try picture(8); XCTAssertEqual(shown(), 6)
        // The mouse moves all the while: that is no picture.
        for _ in 0..<2 { now += 0.08; arrived() }; XCTAssertEqual(shown(), 8); XCTAssertNil(v.settling); try picture(9); XCTAssertEqual(shown(), 9, "and from then on at once")
        // A screen that never rests is shown all the same, and one that is black for good is black.
        away(); try picture(10); for _ in 0..<9 { now += 0.1; try picture(11); XCTAssertEqual(shown(), 9) }; now += 0.2; try picture(12); XCTAssertEqual(shown(), 12)
        // Black in two halves, the old picture still in the second when the first comes; and one that flickers for ever.
        away(); try picture(0, 32, 64); now += 0.05; try picture(0, 0, 32); now += 0.5; v.tick(); XCTAssertEqual(shown(), 12); try picture(13); now += 0.2; v.tick(); XCTAssertEqual(shown(), 13)
        away(); for i in 0..<30 { now += 0.099; try picture(i % 2 == 0 ? 0 : 14); XCTAssertEqual(shown(), 13) }; now += 0.2; try picture(12); XCTAssertEqual(shown(), 12)
        away(); try picture(0); now += 1.9; v.tick(); XCTAssertEqual(shown(), 12); now += 0.2; v.tick(); XCTAssertEqual(shown(), 0)
        // The link goes while the view is away: nothing is said to it, nor to the next one.
        told = []; v.isHidden = true; turn(0.2); v.link = RemoteLink(host: "", port: 0, engine: try desktop()); v.restAfter = 30; v.start(); turn(0.2); XCTAssertEqual(told, [], "it has a time of its own")
        // VNC sends only what changed: shown at once.
        v.isHidden = false; v.restAfter = 0.3; let b = v.link!.engine; v.pictureArrived(); turn(0.03); v.tick(); let n = v.paints; away(); XCTAssertEqual(told, [true, false]); XCTAssertNil(v.settling); XCTAssertNil(b.redrawn)
        try ([0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0, 1, 0, 0, 0, 0, 3, 3, 3, 0] as [UInt8]).withUnsafeBufferPointer { try b.feed($0) }; arrived(); XCTAssertEqual(v.paints, n + 1); XCTAssertEqual(shown(), 3)
    }
    /// Behind the loading page the view is hidden and has no ticks: what came meanwhile is painted when it is shown.
    func testPicturesThatCameWhileHidden() throws {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: .borderless, backing: .buffered, defer: false); w.isReleasedWhenClosed = false
        let v = RemoteDesktopView(frame: NSRect(x: 0, y: 0, width: 300, height: 200)); w.contentView!.addSubview(v); v.isHidden = true
        let c = try desktop(); v.link = RemoteLink(host: "", port: 0, engine: c)
        func picture(_ x: UInt8) throws { let b: [UInt8] = [0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0, 1, 0, 0, 0, 0, x, x, x, 0]; try b.withUnsafeBufferPointer { try c.feed($0) }; v.pictureArrived(); turn(0.05) }
        try picture(0); try picture(9); XCTAssertEqual(v.paints, 0)
        v.isHidden = false; v.start(); XCTAssertEqual(v.paints, 1, "at once, not at a tick")
        let s = try XCTUnwrap(v.shown); s.lock(options: .readOnly, seed: nil); XCTAssertEqual(s.baseAddress.load(as: UInt32.self) & 0xFF_FFFF, 0x090909); s.unlock(options: .readOnly, seed: nil)
    }
    /// What is on the layer, not just that something was painted: first connection, a change, and after Try Again.
    func testThePictureOnTheLayer() throws {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: .borderless, backing: .buffered, defer: false); w.isReleasedWhenClosed = false
        let v = RemoteDesktopView(frame: NSRect(x: 0, y: 0, width: 300, height: 200)); w.contentView = v
        func pixel(_ x: Int, _ y: Int) -> UInt32? {
            guard let s = v.shown else { return nil }; s.lock(options: .readOnly, seed: nil); defer { s.unlock(options: .readOnly, seed: nil) }
            return s.baseAddress.load(fromByteOffset: y * s.bytesPerRow + x * 4, as: UInt32.self) & 0xFF_FFFF
        }
        func fill(_ c: RFBClient, _ x: UInt8, _ y: UInt8, _ n: UInt8, _ m: UInt8, _ bgr: [UInt8]) throws {
            let head: [UInt8] = [0, 0, 0, 1, 0, x, 0, y, 0, n, 0, m, 0, 0, 0, 0], b = head + [[UInt8]](repeating: bgr + [0], count: Int(n) * Int(m)).flatMap { $0 }; try b.withUnsafeBufferPointer { try c.feed($0) }
        }
        for (first, second) in [([1, 2, 3], [4, 5, 6]), ([7, 8, 9], [10, 11, 12])] as [([UInt8], [UInt8])] {
            let c = try desktop(); v.link = RemoteLink(host: "", port: 0, engine: c); v.start(); XCTAssertNil(v.shown, "nothing of the last connection")
            func hex(_ b: [UInt8]) -> UInt32 { UInt32(b[2]) << 16 | UInt32(b[1]) << 8 | UInt32(b[0]) }
            try fill(c, 0, 0, 8, 4, first); v.pictureArrived(); turn(0.02); v.tick(); XCTAssertEqual(pixel(0, 0), hex(first)); XCTAssertEqual(pixel(7, 3), hex(first))
            // Each change goes to every surface in turn.
            for x in 0..<6 { try fill(c, UInt8(x), 1, 1, 1, second); v.pictureArrived(); turn(0.02); v.tick(); for k in 0..<6 { XCTAssertEqual(pixel(k, 1), hex(k <= x ? second : first)) } }
            v.stop()
        }
    }
    /// A live view on a loopback server; `sent` = what it was told since, without the requests for pictures.
    struct Live { let w: NSWindow, v: RemoteDesktopView, link: RemoteLink, sent: () -> [String] }
    func live() throws -> Live {
        let log = RemoteTests.Box(), t = RemoteTests(), ready = expectation(description: "ready")
        let port = t.server { s in
            func get(_ n: Int) -> [UInt8]? { var b = [UInt8](repeating: 0, count: n), k = 0; while k < n { let r = b.withUnsafeMutableBytes { read(s, $0.baseAddress! + k, n - k) }; if r <= 0 { return nil }; k += r }; return b }
            write(s, RemoteTests.hello + [1, 1, 0, 0, 0, 0, 0, 8, 0, 4] + [UInt8](repeating: 0, count: 20), 42); _ = get(14)
            while let t = get(1)?.first {
                switch t {
                case 0: _ = get(19)
                case 2: guard let h = get(3) else { return }; _ = get(4 * (Int(h[1]) << 8 | Int(h[2])))
                case 3: _ = get(9)
                case 4: guard let b = get(7) else { return }; if b[0] == 1 { log.add(String(Int(b[3]) << 24 | Int(b[4]) << 16 | Int(b[5]) << 8 | Int(b[6]), radix: 16)) }
                case 6: guard let h = get(7), let b = get(Int(h[5]) << 8 | Int(h[6])) else { return }; log.add("cut " + String(decoding: b, as: UTF8.self))
                case 5: guard let b = get(5) else { return }; log.add("p\(b[0]) \(b[2]),\(b[4])")
                default: return
                }
            }
        }
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 80, height: 60), styleMask: .borderless, backing: .buffered, defer: false); w.isReleasedWhenClosed = false
        let v = RemoteDesktopView(frame: NSRect(x: 10, y: 10, width: 8, height: 4)); w.contentView!.addSubview(v)
        let link = RemoteLink(host: "127.0.0.1", port: port, engine: RFBClient()); v.link = link
        link.onEvent = { if case .ready = $0 { ready.fulfill() } }; link.start(); wait(for: [ready], timeout: 5)
        v.start(); v.pictureArrived(); turn(0.05); v.tick(); v.layoutSubtreeIfNeeded(); v.layout(); XCTAssertEqual(v.desktopSize.width, 8)
        // On a busy machine the link may be late: what was queued has been handled before the wait for the server's side begins.
        return Live(w: w, v: v, link: link) { let done = RemoteTests.Box(); link.run { _ in done.add("") }; let t = Date(); while done.all.isEmpty, Date().timeIntervalSince(t) < 5 { self.turn(0.01) }; self.turn(0.2); return log.all }
    }
    func key(_ s: String, _ code: UInt16, _ f: NSEvent.ModifierFlags = []) -> NSEvent { NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: f, timestamp: 0, windowNumber: 0, context: nil, characters: s, charactersIgnoringModifiers: s, isARepeat: false, keyCode: code)! }
    func mouse(_ t: NSEvent.EventType, _ x: Double, _ y: Double, _ w: NSWindow) -> NSEvent { NSEvent.mouseEvent(with: t, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)! }

    /// Dead keys and input methods: the word goes in once, and the key that ended it is not lost.
    func testComposedText() throws {
        let l = try live(), v = l.v; defer { l.link.stop() }; let none = NSRange(location: NSNotFound, length: 0)
        v.inputMethod = { e in v.insertText(e.characters!, replacementRange: none); return true }                      // a plain layout: an echo
        v.keyDown(with: key("a", 0)); XCTAssertEqual(l.sent(), ["61"])
        v.inputMethod = { _ in v.setMarkedText("가", selectedRange: NSRange(location: 1, length: 0), replacementRange: none); return true }
        v.keyDown(with: key("r", 15)); XCTAssertEqual(l.sent(), ["61"], "half a word stays here"); XCTAssertTrue(v.hasMarkedText())
        v.inputMethod = { _ in v.insertText("가", replacementRange: none); v.doCommand(by: #selector(NSResponder.insertNewline(_:))); return true }
        v.keyDown(with: key("\r", 36)); XCTAssertEqual(l.sent(), ["61", "100ac00", "ff0d"], "the word, then Return"); XCTAssertFalse(v.hasMarkedText())
        v.setMarkedText("´", selectedRange: none, replacementRange: none); v.inputMethod = { _ in v.insertText("é", replacementRange: none); return true }
        v.keyDown(with: key("e", 14)); XCTAssertEqual(l.sent().last, "e9"); XCTAssertEqual(l.sent().count, 4, "and no e behind it")
        v.setMarkedText("´", selectedRange: none, replacementRange: none); v.inputMethod = { _ in true }
        v.keyDown(with: key("\r", 36)); XCTAssertEqual(l.sent().count, 4, "a key the input method kept")
        v.unmarkText(); XCTAssertEqual(l.sent().last, "b4"); XCTAssertEqual(l.sent().count, 5)
        // A word still open goes before the chord, the menu, the click, and is not lost with the keyboard.
        func open() -> Int { v.setMarkedText("가", selectedRange: none, replacementRange: none); return l.sent().count }
        var n = open(); v.keyDown(with: key("s", 1, .command)); XCTAssertEqual(Array(l.sent().dropFirst(n)), ["100ac00", "ffe3", "73"]); XCTAssertFalse(v.hasMarkedText())
        n = open(); v.selectAll(nil); XCTAssertEqual(Array(l.sent().dropFirst(n)), ["100ac00", "ffe3", "61"])
        l.w.makeFirstResponder(v); n = open(); v.mouseDown(with: mouse(.leftMouseDown, 14.5, 11.5, l.w)); XCTAssertEqual(Array(l.sent().dropFirst(n)), ["100ac00", "p1 4,2"])
        n = open(); XCTAssertTrue(v.resignFirstResponder()); XCTAssertFalse(v.hasMarkedText()); XCTAssertEqual(Array(l.sent().dropFirst(n)), ["100ac00"])
        n = open(); v.sendWindowsKey(); XCTAssertEqual(l.sent().dropFirst(n).first, "100ac00"); n = open(); v.sendControlAltDelete(); XCTAssertEqual(l.sent().dropFirst(n).first, "100ac00")
        n = open(); let home = v.superview!; v.removeFromSuperview(); XCTAssertEqual(Array(l.sent().dropFirst(n)), ["100ac00"], "its tab went behind another"); home.addSubview(v)
        n = l.sent().count; v.deadOption = { code, _ in code == 45 }; v.inputMethod = { _ in v.setMarkedText("~", selectedRange: none, replacementRange: none); return true }
        v.keyDown(with: key("", 45, .option)); XCTAssertEqual(l.sent().count, n); v.inputMethod = { _ in v.insertText("~", replacementRange: none); return true }
        v.keyDown(with: key(" ", 49)); XCTAssertEqual(Array(l.sent().dropFirst(n)), ["7e"], "⌥N, Space on a German layout")
        v.inputMethod = { _ in XCTFail("⌥E stays Alt+E"); return true }; v.keyDown(with: key("", 14, .option)); XCTAssertEqual(l.sent().count, n + 3)
    }
    func testDeadKeysOfRealLayouts() throws {
        let all = TISCreateInputSourceList([kTISPropertyInputSourceType: kTISTypeKeyboardLayout!] as CFDictionary, true).takeRetainedValue() as! [TISInputSource]
        func dead(_ name: String, _ code: UInt16, shift: Bool = false) throws -> Bool {
            let s = try XCTUnwrap(all.first { TISGetInputSourceProperty($0, kTISPropertyInputSourceID).map { Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String } == "com.apple.keylayout." + name })
            return DeadKeys.onlyWithOption(code, shift: shift, layout: DeadKeys.data(s))
        }
        XCTAssertTrue(try dead("German", 45)); XCTAssertTrue(try dead("French", 45)); XCTAssertTrue(try dead("Spanish", 41)); XCTAssertTrue(try dead("Italian", 25))
        XCTAssertFalse(try dead("US", 45), "Shift and ` make it"); XCTAssertFalse(try dead("US", 50)); XCTAssertFalse(try dead("German", 32), "¨ is not ours to type")
        XCTAssertFalse(try dead("German", 22, shift: true), "^ has its own key"); XCTAssertFalse(try dead("German", 0)); XCTAssertFalse(DeadKeys.onlyWithOption(45, shift: false, layout: nil))
    }
    /// ⌘V: text goes with it, the far end's own copy is left alone, and a picture never pastes the text sent before it.
    func testWhatAPasteBrings() throws {
        let l = try live(), v = l.v, b = NSPasteboard(name: .init("sheep-remote-test-\(UUID().uuidString)")); defer { l.link.stop(); b.releaseGlobally() }
        var beeps = 0; v.board = b; v.refuse = { beeps += 1 }; b.clearContents()
        func chord(_ s: String, _ k: UInt16) -> [String] { let n = l.sent().count; v.keyDown(with: key(s, k, .command)); return Array(l.sent().dropFirst(n)) }
        let v1 = ["ffe3", "76"]; XCTAssertEqual(chord("v", 9), v1, "nothing here: the far end's own")
        func picture() { b.clearContents(); b.setData(Data([1]), forType: .png) }
        picture(); XCTAssertEqual(chord("v", 9), v1, "it never had text of ours"); XCTAssertEqual(beeps, 0)
        b.clearContents(); b.setString("one", forType: .string); XCTAssertEqual(chord("v", 9), ["cut one"] + v1)
        picture(); v.keyDown(with: key("c", 8)); XCTAssertEqual(l.sent().last, "63", "typing a c is no copy")
        XCTAssertEqual(chord("v", 9), [], "that would paste \"one\""); XCTAssertEqual(beeps, 1)
        b.clearContents(); XCTAssertEqual(chord("v", 9), [], "nor does an emptied clipboard"); XCTAssertEqual(beeps, 2)
        v.keyDown(with: key("c", 8, .control)); XCTAssertEqual(chord("v", 9), v1, "copied over there since"); XCTAssertEqual(beeps, 2)
        b.clearContents(); b.setString("old", forType: .string); XCTAssertEqual(chord("c", 8), ["ffe3", "63"]); XCTAssertEqual(chord("v", 9), v1, "a picture copied there, which VNC never tells")
        v.cut(nil); XCTAssertEqual(chord("v", 9), v1); b.clearContents(); b.setString("new", forType: .string); XCTAssertEqual(chord("v", 9), ["cut new"] + v1, "copied here after that")
        v.keyDown(with: key("c", 8, .control)); XCTAssertEqual(chord("v", 9), ["cut new"] + v1, "a program stopped with ⌃C is no copy")
        b.clearContents(); b.setString("ไทย", forType: .string); XCTAssertEqual(chord("v", 9), [], "Latin-1 cannot carry it")
        b.clearContents(); b.setString("two", forType: .string); v.farCopied(); XCTAssertEqual(chord("v", 9), v1, "the far copy is the newer one")
    }
    func testPointerStaysInItsPaneAndASplitTakesTheKeyboardFirst() throws {
        let l = try live(), v = l.v, w = l.w; defer { l.link.stop() }
        v.mouseMoved(with: mouse(.mouseMoved, 12.5, 11.5, w)); XCTAssertEqual(l.sent(), ["p0 2,2"])
        v.mouseMoved(with: mouse(.mouseMoved, 12.5, 11.5, w)); XCTAssertEqual(l.sent().count, 1, "told once"); v.mouseMoved(with: mouse(.mouseMoved, 13.5, 55, w)); XCTAssertEqual(l.sent().count, 1, "above the pane")
        let card = NSView(frame: w.contentView!.bounds); w.contentView!.superview!.addSubview(card, positioned: .above, relativeTo: w.contentView)
        v.mouseMoved(with: mouse(.mouseMoved, 14.5, 11.5, w)); XCTAssertEqual(l.sent().count, 1, "over another pane's login card, which lies on this one"); card.removeFromSuperview()
        w.makeFirstResponder(nil); v.pointerNeedsFocus = true
        v.mouseMoved(with: mouse(.mouseMoved, 14.5, 11.5, w)); v.mouseDown(with: mouse(.leftMouseDown, 14.5, 11.5, w)); v.mouseUp(with: mouse(.leftMouseUp, 14.5, 11.5, w))
        XCTAssertEqual(l.sent().count, 1, "the first click only gives it the keyboard"); XCTAssertTrue(w.firstResponder === v)
        v.mouseDown(with: mouse(.leftMouseDown, 14.5, 11.5, w)); v.mouseDragged(with: mouse(.leftMouseDragged, 14.5, 55, w)); v.mouseUp(with: mouse(.leftMouseUp, 14.5, 55, w))
        XCTAssertEqual(Array(l.sent().dropFirst()), ["p1 4,2", "p1 4,0", "p0 4,0"], "a drag goes on outside, held at the edge"); XCTAssertFalse(w.acceptsMouseMovedEvents)
    }
}
