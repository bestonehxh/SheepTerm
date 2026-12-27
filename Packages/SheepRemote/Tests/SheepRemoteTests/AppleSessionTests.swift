import SheepSSH
import XCTest
@testable import SheepRemote
@testable import SheepRemoteCore

/// A whole session with a Mac of our own: login 33, the change to encrypted records, pictures, pointer, clipboard, input.
/// The byte rows are the note's vectors S1-S25; the Mac's half here never uses our message builders.
final class AppleSessionTests: XCTestCase {
    static func hex(_ s: String) -> [UInt8] { AppleLoginTests.hex(s) }
    func hex(_ s: String) -> [UInt8] { Self.hex(s) }
    static func rect(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ enc: Int32) -> [UInt8] { [x, y, w, h].flatMap { [UInt8($0 >> 8), UInt8($0 & 255)] } + AppleLoginTests.be32(Int(UInt32(bitPattern: enc))) }
    static func update(_ rects: [UInt8]...) -> [UInt8] { [0, 0, 0, UInt8(rects.count)] + rects.flatMap { $0 } }
    static let green: [UInt8] = [0, 255, 0, 0]
    static func layout(_ w: Int, _ h: Int) -> [UInt8] {
        var b = hex("0005 05a00384 0b400708 ffffffff 00000004 0001 40000000000000003ff0000000000000 00000001 00000000038405a0 0000000007080b40 00000001 2020000100ff00ff00ff100800000000")
        b[6] = UInt8(w >> 8); b[7] = UInt8(w & 255); b[8] = UInt8(h >> 8); b[9] = UInt8(h & 255); return rect(0, 0, 0, 0, 1105) + [0, UInt8(b.count)] + b
    }

    /// The Mac behind a whole session.
    final class Mac {
        let c: RFBClient, login: AppleLoginTests.FakeMac
        var out: AppleRecords.Sealer?, into: AppleRecords.Opener?
        /// Everything the client sent since the last look: clear bytes, then one entry a record.
        var records: [[UInt8]] = []
        static let greeting = Array("RFB 003.889\n".utf8)
        static let all: [UInt8] = [UInt8](repeating: 0xFF, count: 16)

        init(user: String = "nok", password: String? = "p@ss", proves: Bool = false, strips: Int = 0, account: (String, String) = ("nok", "p@ss")) {
            c = RFBClient(user: user, password: password, provesItself: proves, videoStrips: strips); c.group = AppleLoginTests.small
            login = .init(user: account.0, password: account.1, group: AppleLoginTests.small)
        }
        func px(_ x: Int, _ y: Int) -> UInt32 { c.fb.px[y * c.fb.width + x] & 0xFFFFFF }
        func tell(_ b: [UInt8]) throws { try b.withUnsafeBufferPointer { try c.feed($0) } }
        /// In a record.
        func say(_ b: [UInt8]) throws { try tell(out!.seal(b)) }
        func heard() throws -> [[UInt8]] { var r: [[UInt8]] = []; let o = c.takeOutput(); try into!.open(o) { r.append($0) }; return r }
        /// Up to the question about the key.
        func greet(_ offered: [UInt8] = [30, 33, 36, 35]) throws {
            try tell(Self.greeting); XCTAssertEqual(c.takeOutput(), Self.greeting); try tell([UInt8(offered.count)] + offered)
            if offered.contains(33) { try answer() }
        }
        func answer() throws { let o = c.takeOutput(); if o.isEmpty { return }; if let b = try login.hear(o) { try tell(b) } }
        func proceed() throws { c.trust(); if let f = c.failure { throw f }; try answer(); try answer() }
        static func hello(flags: Int = 0, knows: [UInt8] = all, w: Int = 8, h: Int = 4) -> [UInt8] {
            let n = [0, 0] + AppleLoginTests.be32(flags) + knows + Array("Mac mini".utf8)
            return [0, UInt8(w), 0, UInt8(h)] + [UInt8](repeating: 0, count: 16) + AppleLoginTests.be32(n.count) + n
        }
        /// The keys as an update of one rectangle; what `behind` holds follows in the same read, in records.
        func keys(count: Int = 1) throws -> [UInt8] {
            let k = Array(sha256(login.sessionKey).prefix(16)), key = SheepRemoteCore.random(16), iv = SheepRemoteCore.random(16)
            func wrap(_ b: [UInt8]) throws -> [UInt8] { try BlockCipherStream(mode: .cbcEncrypt, key: k, iv: [UInt8](repeating: 0, count: 16)).process(b) }
            out = try .init(.init(key: key, iv: iv)); into = try .init(.init(key: key, iv: iv))
            return [0, 0, 0, UInt8(count)] + rect(0, 0, 0, 0, 1103) + [0, 0, 0, 1] + (try wrap(key)) + (try wrap(iv))
        }
        /// The clear part of our start, as the note has it, and then the start of the records.
        func start(flags: Int = 0, knows: [UInt8] = all, behind: [UInt8] = []) throws {
            try greet(); XCTAssertEqual(c.fingerprint, sha256(login.spki).map { String(format: "%02x", $0) }.joined()); try proceed(); try run(flags: flags, knows: knows, behind: behind)
        }
        func run(flags: Int = 0, knows: [UInt8] = all, behind: [UInt8] = []) throws {
            XCTAssertEqual(c.takeOutput(), [0xC1]); XCTAssertFalse(c.ready); try tell(Self.hello(flags: flags, knows: knows))
            if flags & 4 == 0 { try begin(behind) }
        }
        func begin(_ behind: [UInt8] = []) throws {
            XCTAssertEqual(c.takeOutput(), hex("""
                2100003e0001 00000002 000000070000000100000000 0000001b0000000200000001 b0000801 00000000 00000000 00000000 00000000 00000000 00000000 00000000
                120000010001000100000001 0a000001
                0200000d 00000010 00000006 00000001 00000000 00000450 0000044c 00000451 00000455 00000453 00000456 ffffff11 ffffff21 0000044d
                """))
            try tell(hex("1400000400010004")); XCTAssertFalse(c.ready); XCTAssertEqual(c.takeOutput(), [])
            let k = try keys(); try tell(k + (behind.isEmpty ? [] : out!.seal(behind)))
            XCTAssertTrue(c.ready); let o = c.takeOutput(); XCTAssertEqual(Array(o.prefix(8)), hex("1200000200010000"))
            try into!.open(Array(o.dropFirst(8))) { records.append($0) }
        }
    }

    // MARK: login and start

    func testAWholeStart() throws {
        let m = Mac(); try m.start(); XCTAssertEqual(m.login.name, "nok"); XCTAssertEqual(m.c.name, "Mac mini"); XCTAssertEqual(m.c.farEnd, .mac); XCTAssertTrue(m.c.loginSent)
        XCTAssertEqual(m.records.count, 5); XCTAssertEqual(m.records[0], hex("00000000 20180001 00ff00ff00ff 100800000000")); XCTAssertEqual(m.records[1].count, 4 + 13 * 4)
        XCTAssertEqual(m.records[2], hex("1500000100000000")); XCTAssertEqual(m.records[3], hex("0300 0000 0000 0008 0004"))
        XCTAssertEqual(m.records[4], hex("0900000100000000 0000 0000 0008 0004"), "S2: pictures come by themselves")
        try m.say(Self.update(Self.rect(1, 1, 1, 1, 0) + Self.green)); XCTAssertEqual(m.px(1, 1), 0x00FF00); XCTAssertEqual(m.c.updates, 1)
        XCTAssertEqual(try m.heard(), [], "nothing is asked for again")
    }
    /// The keys and the first encrypted picture in one read, and everything a byte at a time.
    func testTheFirstRecordBehindTheKeysAndSingleBytes() throws {
        let m = Mac(); try m.start(behind: Self.update(Self.rect(0, 0, 1, 1, 0) + Self.green)); XCTAssertEqual(m.c.updates, 1)
        let s = Mac(); try s.greet(); try s.proceed(); XCTAssertEqual(s.c.takeOutput(), [0xC1]); for b in Mac.hello() { try s.tell([b]) }
        _ = s.c.takeOutput(); for b in try s.keys() + s.out!.seal(Self.update(Self.rect(0, 0, 1, 1, 0) + Self.green)) { try s.tell([b]) }; XCTAssertEqual(s.c.updates, 1)
    }
    func testNothingLeavesBeforeTheKeyIsTrusted() throws {
        let m = Mac(password: nil); try m.greet(); XCTAssertNotNil(m.c.fingerprint); XCTAssertEqual(m.c.takeOutput(), []); XCTAssertNil(m.c.wantsLogin)
        m.c.trust(); XCTAssertEqual(m.c.wantsLogin, .userAndPassword); XCTAssertEqual(m.c.takeOutput(), [])
        m.c.login(user: "nok", password: "p@ss"); XCTAssertNil(m.c.wantsLogin); try m.answer(); try m.answer(); try m.run(); XCTAssertTrue(m.c.ready)
    }
    func testAWrongPasswordIsTheUsersToCorrect() throws {
        let m = Mac(password: "no"); try m.greet(); XCTAssertThrowsError(try m.proceed()) { XCTAssertEqual(($0 as? RemoteError)?.refused, true) }
        let long = Mac(user: String(repeating: "x", count: 400)); try long.greet(); XCTAssertThrowsError(try long.proceed()) { XCTAssertTrue("\($0)".contains("too long")) }
    }
    /// Whoever answers in the Mac's place offers something it can read: that is a change to be asked about.
    func testAServerThatStopsProvingItselfIsAskedAbout() throws {
        for offered in [[30], [2], [1], [30, 2]] as [[UInt8]] {
            let m = Mac(proves: true); try m.greet(offered); XCTAssertEqual(m.c.fingerprint, RFBClient.noProof); XCTAssertEqual(m.c.takeOutput(), [], "\(offered)"); XCTAssertFalse(m.c.loginSent)
            m.c.trust(); XCTAssertFalse(m.c.takeOutput().isEmpty); XCTAssertNil(m.c.failure)
        }
        let old = RFBClient(password: "x", provesItself: true); try Array("RFB 003.003\n\0\0\0\u{2}".utf8 + [UInt8](repeating: 7, count: 16)).withUnsafeBufferPointer { try old.feed($0) }
        XCTAssertEqual(old.fingerprint, RFBClient.noProof); XCTAssertEqual(old.takeOutput(), Array("RFB 003.003\n".utf8)); old.trust(); XCTAssertEqual(old.takeOutput().count, 16, "its challenge had come already")
        let same = Mac(proves: true); try same.start(); XCTAssertTrue(same.c.ready)
    }
    /// A Mac that has a VNC password of its own and a host saved with only that.
    func testAVNCPasswordAloneStaysOne() throws {
        let m = Mac(user: ""); try m.greet([2, 30]); XCTAssertEqual(m.c.takeOutput(), [2])
        let b = RFBClient(password: "x"); try (Mac.greeting + [3, 30, 33, 2]).withUnsafeBufferPointer { try b.feed($0) }; XCTAssertEqual(b.takeOutput().last, 2)
        // An app without the Mac's own session (Windows, Linux) must never begin a login that waits for its key to be trusted.
        for (user, offered, chosen) in [("nok", [3, 33, 30, 2], 30), ("", [2, 33, 2], 2)] as [(String, [UInt8], UInt8)] {
            let c = RFBClient(user: user, password: "x", macSession: false); try (Mac.greeting + offered).withUnsafeBufferPointer { try c.feed($0) }
            XCTAssertEqual(c.takeOutput(), Array("RFB 003.008\n".utf8) + [chosen]); XCTAssertNil(c.fingerprint)
        }
        let n = RFBClient(); try (Mac.greeting + [3, 30, 33, 2]).withUnsafeBufferPointer { try n.feed($0) }; XCTAssertNotEqual(n.takeOutput().last, 2, "nothing saved: the login that proves the Mac")
    }
    func testNoEncryptionNoSession() throws {
        for bad in [Self.update(Self.rect(0, 0, 1, 1, 0) + Self.green), Self.update(Self.layout(8, 4)), Self.update(Self.rect(0, 0, 8, 4, -223))] {
            let m = Mac(); try m.greet(); try m.proceed(); _ = m.c.takeOutput(); try m.tell(Mac.hello()); XCTAssertThrowsError(try m.tell(bad)); XCTAssertFalse(m.c.ready); XCTAssertTrue(m.c.fb.isBlack)
        }
        let m = Mac(); try m.greet(); try m.proceed(); _ = m.c.takeOutput(); try m.tell(Mac.hello()); _ = m.c.takeOutput()
        var got = 0; m.c.onClipboard = { _ in got += 1 }; m.c.onCopied = { got += 1 }; m.c.key(.shift, down: true); m.c.pointer(x: 1, y: 1, buttons: 0); m.c.text("x")
        try m.tell(hex("0300000000000001 41")); XCTAssertEqual(got, 0, "nothing unencrypted reaches the Mac's clipboard"); XCTAssertEqual(m.c.takeOutput(), [], "and nothing typed goes")
    }
    func testNewKeysInTheMiddle() throws {
        let m = Mac(); try m.start(); let old = (m.out!, m.into!), change = try m.keys(); try m.tell(old.0.seal(change)); var last: [UInt8] = []; try old.1.open(m.c.takeOutput()) { last = $0 }
        XCTAssertEqual(last, hex("1200000200010000")); try m.say(Self.update(Self.rect(0, 0, 1, 1, 0) + Self.green)); XCTAssertEqual(m.c.updates, 2); m.c.pointer(x: 1, y: 1, buttons: 0); XCTAssertEqual(try m.heard(), [hex("050000010001")])
    }

    // MARK: someone else's session
    func testSessionQuestion() throws {
        for (mask, choice) in [(7, 1), (3, 1), (5, 0), (1, 0)] {
            let m = Mac(); try m.start(flags: 4); try m.tell([0, 14, 0, 1] + AppleLoginTests.be32(mask) + [UInt8](repeating: 0, count: 8)); let a = m.c.takeOutput()
            XCTAssertEqual(a.count, 74); XCTAssertEqual(Array(a.prefix(10)), [0, 72, 0, 1, 0, 0, 0, 0, UInt8(choice), 0]); XCTAssertTrue(m.c.waitsForPerson)
            try m.tell([0, 3, 0, 1, 0]); XCTAssertFalse(m.c.waitsForPerson); try m.begin(); XCTAssertTrue(m.c.ready)
        }
        let no = Mac(); try no.start(flags: 4); try no.tell([0, 14, 0, 1, 0, 0, 0, 1] + [UInt8](repeating: 0, count: 8)); XCTAssertThrowsError(try no.tell([0, 3, 0, 1, 1]))
        let none = Mac(); try none.start(flags: 4); XCTAssertThrowsError(try none.tell([0, 14, 0, 1, 0, 0, 0, 4] + [UInt8](repeating: 0, count: 8)))
    }

    // MARK: pictures
    func testZlibPictures() throws {                                             // S16, S17
        let m = Mac(); try m.start(); func px(_ x: Int) -> UInt32 { m.px(x, 0) }
        let one = hex("00000001 0000000000020001 00000006 00000014 7801000800f7ff 0000ff0000ff0000 000000ffff")
        try m.say(one); XCTAssertEqual([px(0), px(1)], [0xFF0000, 0x00FF00])
        try m.say(hex("00000001 0002000000010001 00000006 0000000e 000400fbff ff000000 000000ffff")); XCTAssertEqual(px(2), 0x0000FF)
        let b = Mac(); try b.start(); XCTAssertThrowsError(try b.say(hex("00000001 0002000000010001 00000006 0000000e 000400fbff ff000000 000000ffff")), "the middle of a stream")
        let out = Mac(); try out.start(); XCTAssertThrowsError(try out.say(Self.update(Self.rect(8, 0, 1, 1, 6) + [0, 0, 0, 0]))); let big = Mac(); try big.start(); XCTAssertThrowsError(try big.say(Self.update(Self.rect(0, 0, 1, 1, 6) + [0x7F, 0, 0, 0])))
        let short = Mac(); try short.start(); XCTAssertThrowsError(try short.say(hex("00000001 0000000000030001 00000006 00000014 7801000800f7ff 0000ff0000ff0000 000000ffff")), "fewer pixels than it says")
    }
    func testLayoutsArmAgainButNotForEver() throws {                             // S21
        let m = Mac(); try m.start(); let s21 = hex("""
            0000000000000000 00000451 004c 0005 05a003840b400708 ffffffff 00000004 0001 40000000000000003ff0000000000000 00000001 00000000038405a0 0000000007080b40 00000001 2020000100ff00ff00ff100800000000
            """)
        try m.say(Self.update(s21)); XCTAssertEqual(m.c.fb.width, 2880); XCTAssertEqual(m.c.fb.height, 1800)
        XCTAssertEqual(try m.heard(), [hex("03000000000 00b400708"), hex("09000001000000000000 00000b400708")]); XCTAssertEqual(Self.layout(2880, 1800), s21)
        for _ in 0..<2 { try m.say(Self.update(s21)); XCTAssertEqual(try m.heard().count, 2) }
        for _ in 0..<5 { try m.say(Self.update(s21)); XCTAssertEqual(try m.heard(), [], "a Mac that answers each request with a layout") }
        try m.say(Self.update(Self.layout(64, 48))); XCTAssertEqual(try m.heard().count, 2); XCTAssertEqual(m.c.fb.width, 64)
        for bad in [Array(s21.dropLast(56)), s21] { let n = Mac(); try n.start(); var b = bad; b[13] = 20; b[31] = 2; XCTAssertThrowsError(try n.say(Self.update(b))) }
        let zero = Mac(); try zero.start(); XCTAssertThrowsError(try zero.say(Self.update(Self.layout(0, 0)))); let two = Mac(); try two.start(); try two.say(Self.update(Self.rect(0, 0, 9, 9, -223))); XCTAssertEqual(try two.heard().count, 2)
    }
    func testTheBrakeLetsGoWithTime() throws {
        let m = Mac(); var t = 100.0; m.c.clock = { t }; try m.start(); let l = Self.layout(8, 4); for _ in 0..<6 { try m.say(Self.update(l)) }; _ = try m.heard()
        t += 0.5; try m.say(Self.update(l)); XCTAssertEqual(try m.heard(), []); t += 3; try m.say(Self.update(l)); XCTAssertEqual(try m.heard().count, 2, "a lock hours later")
    }
    func testPausedAndBack() throws {
        let m = Mac(); try m.start(); m.c.setPaused(true); try m.say(Self.update(Self.layout(16, 8))); XCTAssertEqual(try m.heard(), []); m.c.setPaused(false)
        XCTAssertEqual(try m.heard(), [hex("03000000000000100008"), hex("09000001000000000000000000100008")])
    }

    // MARK: pointer
    func testPointerShapes() throws {                                            // S8, S9, S22
        let m = Mac(); try m.start(); XCTAssertNil(m.c.pointerShape)
        try m.say(Self.update(hex("0001000100020002 00000450 000007d1 00000020 7801 001400ebff 0000ff0000800000 00000000ffffff00 ff8000ff 000000ffff")))
        let s = PointerShape(width: 2, height: 2, hotX: 1, hotY: 1, pixels: [0, 0, 255, 255, 0, 128, 0, 128, 0, 0, 0, 0, 255, 255, 255, 255]); XCTAssertEqual(m.c.pointerShape, s); XCTAssertEqual(m.c.pointerShapes, 1)
        try m.say(Self.update(Self.rect(0, 0, 1, 1, -239) + [1, 2, 3, 0, 0x80])); XCTAssertEqual(m.c.pointerShape?.pixels, [1, 2, 3, 255])
        try m.say(Self.update(hex("0000000000000000 00000450 000007d1 00000000"))); XCTAssertEqual(m.c.pointerShape, s, "by its number")
        try m.say(Self.update(hex("0064 00c8 00000000 0000044c"))); XCTAssertEqual(m.c.pointerShapes, 3)
        try m.say(Self.update(hex("0000000000000000 00000450 00000005 00000000"))); XCTAssertEqual(m.c.pointerShape, s, "a number never sent")
        for n in 0..<200 { try m.say(Self.update(Self.rect(0, 0, 1, 1, 1104) + AppleLoginTests.be32(n) + AppleLoginTests.be32(16) + hex("7801 000500faff 0101010101 000000ffff").prefix(17).suffix(17).prefix(16))) }
        XCTAssertThrowsError(try m.say(Self.update(Self.rect(0, 0, 5000, 5000, 1104) + [0, 0, 0, 1, 0, 0, 0, 1, 0])))
    }

    // MARK: what else a Mac says
    func testNoticesAndUnknownThings() throws {                                  // S10, S11, S12, S13, S24
        let m = Mac(); try m.start()
        try m.say(Self.update(hex("0000000000000000 00000455 0018 0001 00000001 0010 6f72672e6578616d706c652e6b657973"), hex("0000000000000000 00000453 000c 0001 0002 1000a001 1000a002"),
                              hex("0000000000000000 00000456 0024 0002 00000001 00000000 0008 0004 0004 54657374312c3100 6f6e6500 74776f00 00000007"),
                              hex("0000000000000000 000003f2 0024 00010001 00000000 170c00000001 170d00000001 00000000000000000000000000000000"), Self.rect(0, 0, 1, 1, 0) + Self.green)); XCTAssertEqual(m.c.updates, 1); XCTAssertEqual(m.px(0, 0), 0x00FF00)
        try m.say([99, 1, 2, 3]); try m.say(Self.update(Self.rect(0, 0, 1, 1, 4242) + [1, 2, 3])); try m.say(hex("1400000400010002")); XCTAssertEqual(try m.heard(), [], "no key was pressed: not the user's copy")
        try m.say(Self.update(Self.rect(1, 0, 1, 1, 0) + Self.green)); XCTAssertEqual(m.px(1, 0), 0x00FF00, "the session goes on")
        m.c.key(.shift, down: true); m.c.key(.shift, down: false); _ = try m.heard(); try m.say(hex("1400000400010002")); XCTAssertEqual(try m.heard(), [hex("0b00000000000000")])
    }
    func testClipboardFromTheMac() throws {                                      // S14, S15
        let m = Mac(); try m.start(); var got: [String] = [], copies = 0; m.c.onClipboard = { got.append($0) }; m.c.onCopied = { copies += 1 }
        let s14 = hex("""
            1f00000000000000 0000005e 0000006a 7801005e00a1ff 00000002 0000000d6f72672e6578616d706c652e78 00000000 00000001 000000016b 000000027631 000000020102
            00000016 7075626c69632e757466382d706c61696e2d74657874 0000000000000000 0000000a68c3a96c6c6f20e29c93 000000ffff
            """)
        try m.say(s14); XCTAssertEqual(got, []); XCTAssertEqual(copies, 0); m.c.pointer(x: 0, y: 0, buttons: 1)
        try m.say(s14); XCTAssertEqual(got, ["héllo ✓"]); XCTAssertEqual(copies, 1); try m.say(hex("1f00000000000000 00000000 00000007 78010000 00ffff")); XCTAssertEqual(got.count, 1)
        for i in 16..<s14.count { var b = s14; b[i] ^= 0x55; try m.say(b) }                          // damaged text is no text; the session stays
        var n = got.count; try m.say([0x1F, 0, 0, 0, 0, 0, 0, 0] + AppleLoginTests.be32(1 << 30) + AppleLoginTests.be32(100_000)); try m.say([UInt8](repeating: 7, count: 60_000)); try m.say([UInt8](repeating: 7, count: 40_000)); XCTAssertEqual(got.count, n, "a film passes by")
        try m.say(s14); n += 1; XCTAssertEqual(got.count, n)
    }
    func testClipboardToTheMac() throws {
        let m = Mac(); try m.start(); var ran = 0, got: [String] = []; m.c.onClipboard = { got.append($0) }; m.c.key(.shift, down: true); _ = try m.heard()
        for t in ["ไทย 中文 ✓", String(repeating: "ก", count: 30_000)] {
            XCTAssertTrue(m.c.offerClipboard(t) { ran += 1 }); let r = try m.heard(), b = r.flatMap { $0 }; XCTAssertEqual(Array(b.prefix(8)), hex("1f00000000000000"))
            var h = In(Array(b[8...])); let whole = try h.be16() << 16 | h.be16(), n = try h.be16() << 16 | h.be16(); XCTAssertEqual(n, h.left)
            let plain = try XCTUnwrap(commonInflate(try h.take(n), whole)); XCTAssertEqual(plain.count, whole); XCTAssertEqual(Array(plain.prefix(4)), [0, 0, 0, 1]); XCTAssertEqual(Array(plain.suffix(t.utf8.count)), Array(t.utf8))
            try m.say(b.count > 65_000 ? Array(b.prefix(0)) : b); XCTAssertEqual(got, [], "our own text come back is no copy")
        }
        XCTAssertEqual(ran, 2); XCTAssertTrue(m.c.holdsOurText); XCTAssertFalse(m.c.offerClipboard(String(repeating: "x", count: 5 << 20)) { ran += 1 }); XCTAssertEqual(ran, 2)
    }
    /// Another reader than ours: the system's.
    func commonInflate(_ z: [UInt8], _ n: Int) -> [UInt8]? { (try? (Data(z.dropFirst(2)) + Data([3, 0]) as NSData).decompressed(using: .zlib)).map { Array($0 as Data) } }

    // MARK: input
    func testKeysAndMouse() throws {
        let m = Mac(); try m.start()
        m.c.key(.alt, down: true); m.c.key(.windows, down: true); XCTAssertEqual(try m.heard(), [hex("040100000000ffe7"), hex("040100000000ffeb")], "Option and Command")
        for (ours, theirs) in [(1, 1), (2, 4), (4, 2), (7, 7), (0, 0)] as [(UInt8, UInt8)] { m.c.pointer(x: 3, y: 2, buttons: ours); XCTAssertEqual(try m.heard(), [[5, theirs, 0, 3, 0, 2]]) }
        m.c.pointer(x: -5, y: 900, buttons: 0); XCTAssertEqual(try m.heard(), [[5, 0, 0, 0, 0, 3]]); m.c.text("ก"); XCTAssertEqual(try m.heard().count, 2)
        // Without the Mac's login the buttons are still in its order.
        let o = RFBClient(user: "a", password: "b"); XCTAssertEqual(o.pointerShapes, 0)
    }
    func testScroll() throws {
        let m = Mac(); try m.start(); XCTAssertTrue(m.c.takesScroll)
        m.c.scroll(x: 3, y: 2, Scroll(lineX: 0, lineY: -2, x: 1.5, y: -20, phase: 2, momentum: 0, precise: true, natural: true))
        XCTAssertEqual(try m.heard(), [hex("1700 0036 0001 000b 0000 fffe 0000 00002666 fffe0000 00000000 00000002 ffffffec 00000000 00000002 00000000 00000001 00000006 0003 0002")])
        m.c.scroll(x: 0, y: 0, Scroll(lineX: 99_999, lineY: 0, x: .infinity, y: .nan, phase: 0, momentum: 0, precise: false, natural: false)); XCTAssertEqual(try m.heard().first?.count, 58)
        let old = Mac(); try old.start(knows: [UInt8](repeating: 0, count: 16)); XCTAssertFalse(old.c.takesScroll); old.c.scroll(x: 0, y: 0, Scroll(lineX: 0, lineY: 1, x: 0, y: 1, phase: 0, momentum: 0, precise: false, natural: false)); XCTAssertEqual(try old.heard(), [])
        old.c.wheel(x: 1, y: 1, dx: 0, dy: 120); XCTAssertEqual(try old.heard(), [hex("050800010001"), hex("050000010001")])
    }

    // MARK: nonsense
    /// The records are whole, their content is not: an error or nothing, never a crash.
    func testRandomMessages() throws {
        var kinds: [[UInt8]] = [Self.update(Self.layout(8, 4)), hex("1400000400010002"), Self.update(hex("0001000100020002 00000450 000007d1 00000020 7801 001400ebff 0000ff0000800000 00000000ffffff00 ff8000ff 000000ffff")), hex("00000001 0000000000020001 00000006 00000014 7801000800f7ff 0000ff0000ff0000 000000ffff")]
        kinds.append(Self.update(Self.rect(0, 0, 3, 3, -239) + [UInt8](repeating: 9, count: 42))); var ended = 0, m = Mac(); try m.start(); m.c.key(.shift, down: true)
        for _ in 0..<3000 {
            var b = kinds.randomElement()!; for _ in 0..<Int.random(in: 1...4) { b[Int.random(in: 0..<b.count)] = UInt8.random(in: 0...255) }; if Bool.random() { b.removeLast(Int.random(in: 0..<b.count)) }
            do { try m.say(b) } catch { ended += 1; if ended > 60 { return }; m = Mac(); try m.start(); m.c.key(.shift, down: true) }
        }
    }
}
