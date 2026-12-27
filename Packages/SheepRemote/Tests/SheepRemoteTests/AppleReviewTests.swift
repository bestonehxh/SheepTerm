import AppKit
import XCTest
@testable import SheepRemote
@testable import SheepRemoteCore

/// What a reading of the Mac's half found: each of these failed before.
final class AppleReviewTests: XCTestCase {
    typealias A = AppleSessionTests
    typealias Mac = AppleSessionTests.Mac
    func feed(_ c: RemoteEngine, _ b: [UInt8]) throws { try b.withUnsafeBufferPointer { try c.feed($0) } }

    /// 1: an update without rectangles from a Mac on login 30 / 2 / none.
    func testEmptyUpdateFromAMacWithoutRecords() throws {
        let c = RFBClient(); try feed(c, Mac.greeting + [1, 1, 0, 0, 0, 0, 0, 8, 0, 4] + [UInt8](repeating: 0, count: 20)); XCTAssertTrue(c.ready); XCTAssertEqual(c.farEnd, .mac); _ = c.takeOutput()
        try feed(c, A.update(A.rect(0, 0, 1, 1, 0) + A.green)); XCTAssertEqual(c.takeOutput().first, 3, "a normal update is followed by a request")
        try feed(c, [0, 0, 0, 0]); XCTAssertEqual(c.takeOutput().first, 3, "an empty one too")
        let pc = RFBClient(); try feed(pc, RemoteTests.hello + [1, 1, 0, 0, 0, 0, 0, 8, 0, 4] + [UInt8](repeating: 0, count: 20)); _ = pc.takeOutput(); try feed(pc, [0, 0, 0, 0]); XCTAssertEqual(pc.takeOutput().first, 3, "PC: fine")
    }
    /// 1b: shown again in the middle of an update: the request goes at once and none after it.
    func testShownAgainInTheMiddleOfAnUpdate() throws {
        let c = RFBClient(); try feed(c, Mac.greeting + [1, 1, 0, 0, 0, 0, 0, 8, 0, 4] + [UInt8](repeating: 0, count: 20)); _ = c.takeOutput()
        let u = A.update(A.rect(0, 0, 1, 1, 0) + A.green); c.setPaused(true); try feed(c, Array(u.prefix(10))); c.setPaused(false)
        XCTAssertEqual(c.takeOutput(), [], "nothing while it is still sending"); try feed(c, Array(u.dropFirst(10))); XCTAssertEqual(c.takeOutput().first, 3)
    }
    /// 2: a burst of equal layouts, then quiet: the last one must still be answered some time.
    func testTheLastLayoutOfABurstIsAnswered() throws {
        let m = Mac(); var t = 100.0; m.c.clock = { t }; try m.start(); let l = A.layout(8, 4); var last = 0
        for _ in 0..<5 { t += 0.3; try m.say(A.update(l)); last = try m.heard().count }
        t += 5; try m.say(A.update(A.rect(0, 0, 1, 1, 0) + A.green)); try m.say([0x14, 0, 0, 4, 0, 1, 0, 4]); last += try m.heard().count
        XCTAssertGreaterThan(last, 0, "never armed again after the last layout")
    }
    /// 3: the size of the RFB kind has no brake.
    func testDesktopSizeHasABrake() throws {
        let m = Mac(); m.c.clock = { 1 }; try m.start(); var n = 0; for _ in 0..<200 { try m.say(A.update(A.rect(0, 0, 8, 4, -223))); n += try m.heard().count }
        XCTAssertLessThan(n, 100, "sent \(n) requests for 200 equal sizes at one moment")
    }
    /// A Mac that answers every request with the same layout: three at once, then one a second.
    func testALoopOfLayoutsStaysSlow() throws {
        let m = Mac(); var t = 100.0; m.c.clock = { t }; try m.start(); var n = 0
        for _ in 0..<1000 { t += 0.01; try m.say(A.update(A.layout(8, 4))); n += try m.heard().count }
        XCTAssertGreaterThan(n, 2 * 8); XCTAssertLessThan(n, 2 * 16, "10 s")
    }
    /// 4: A given by us, X copied there, then A copied there again.
    func testCopyingOurOldTextAgain() throws {
        let m = Mac(); try m.start(); var got: [String] = []; m.c.onClipboard = { got.append($0) }; m.c.key(.shift, down: true)
        XCTAssertTrue(m.c.offerClipboard("A") {}); _ = try m.heard()
        try m.say(Apple.clipboard("A")); XCTAssertEqual(got, [], "echo"); try m.say(Apple.clipboard("X")); XCTAssertEqual(got, ["X"]); try m.say(Apple.clipboard("A")); XCTAssertEqual(got, ["X", "A"])
        // This Mac copies X again and pastes: over there is A now.
        _ = try m.heard(); XCTAssertTrue(m.c.offerClipboard("X") {}); XCTAssertEqual(try m.heard().first?.first, 0x1F, "X has to be sent, the far clipboard holds A")
    }
    /// 5: a still screen whose one picture comes in two reads. `.shown` waits for the black patience.
    func testAStillScreenIsShownAtOnce() {
        let shown = expectation(description: "shown"), t0 = Date(); var took = 0.0
        let port = RemoteTests().server { s in
            var b = [UInt8](repeating: 0, count: 4096)
            write(s, RemoteTests.hello + [1, 1, 0, 0, 0, 0, 0, 8, 0, 4] + [UInt8](repeating: 0, count: 20), 42); usleep(200_000); _ = read(s, &b, 4096)
            let px = A.update(A.rect(0, 0, 8, 4, 0) + [UInt8](repeating: 200, count: 128)); write(s, px, 20); usleep(200_000); write(s, Array(px[20...]), px.count - 20); sleep(12)
        }
        let link = RemoteLink(host: "127.0.0.1", port: port, engine: RFBClient()); link.onEvent = { if case .shown = $0 { took = Date().timeIntervalSince(t0); shown.fulfill() } }
        link.start(); wait(for: [shown], timeout: 11); link.stop(); XCTAssertLessThan(took, 2, "shown after \(took) s")
    }
    /// 6: logged in, but the keys never come, and a sign of life does.
    func testAMacThatNeverEncryptsIsLeft() {
        let ended = expectation(description: "ended")
        let port = RemoteTests().server { s in
            var b = [UInt8](repeating: 0, count: 4096); let mac = AppleLoginTests.FakeMac(user: "nok", password: "p@ss", group: AppleLoginTests.small)
            write(s, Mac.greeting, 12); _ = read(s, &b, 12); write(s, [1, 33] as [UInt8], 2)
            for _ in 0..<3 { while true { let n = read(s, &b, 4096); if n <= 0 { return }; if let r = try? mac.hear(Array(b[..<n])) { write(s, r, r.count); break } } }
            _ = read(s, &b, 1); let h = Mac.hello(); write(s, h, h.count)
            for _ in 0..<20 { if write(s, [0x14, 0, 0, 4, 0, 1, 0, 4] as [UInt8], 8) < 0 { return }; usleep(300_000) }
        }
        let e = RFBClient(user: "nok", password: "p@ss"); e.group = AppleLoginTests.small; let link = RemoteLink(host: "127.0.0.1", port: port, engine: e); link.patience = 1000
        link.onEvent = { [unowned link] in switch $0 { case .certificate: link.trust(); case .ended(let why, _): print("ended:", why); ended.fulfill(); default: break } }
        link.start(); wait(for: [ended], timeout: 4); link.stop()
    }
}
@MainActor final class AppleReviewViewTests: XCTestCase {
    func turn(_ s: Double) { RunLoop.main.run(until: Date() + s) }
    func feed(_ c: RemoteEngine, _ b: [UInt8]) throws { try b.withUnsafeBufferPointer { try c.feed($0) } }
    /// 7: the far screen halves its pixels, the picture stays as large: the pointer has to grow.
    func testThePointerFollowsTheResolution() throws {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 50), styleMask: .borderless, backing: .buffered, defer: false); w.isReleasedWhenClosed = false
        let v = RemoteDesktopView(frame: NSRect(x: 0, y: 0, width: 100, height: 50)); w.contentView = v
        let c = RFBClient(); try feed(c, RemoteTests.hello + [1, 1, 0, 0, 0, 0, 1, 144, 0, 200] + [UInt8](repeating: 0, count: 20))
        v.link = RemoteLink(host: "", port: 0, engine: c); v.start(); v.pictureArrived(); turn(0.05); v.tick(); v.layout(); XCTAssertEqual(v.desktopSize.width, 400)
        try feed(c, AppleSessionTests.update(AppleSessionTests.rect(0, 0, 16, 16, -239) + [UInt8](repeating: 255, count: 16 * 16 * 4 + 32))); v.pointerChanged(); XCTAssertEqual(v.pointer.image.size.width, 4)
        try feed(c, AppleSessionTests.update(AppleSessionTests.rect(0, 0, 200, 100, -223))); v.pictureArrived(); turn(0.05); v.tick(); v.layout(); XCTAssertEqual(v.desktopSize.width, 200)
        XCTAssertEqual(v.pointer.image.size.width, 8, "still the scale of the old screen")
    }
    /// 8: a hot spot outside the picture.
    func testHotSpotOutside() throws {
        let c = RFBClient(); try feed(c, RemoteTests.hello + [1, 1, 0, 0, 0, 0, 0, 8, 0, 4] + [UInt8](repeating: 0, count: 20))
        try feed(c, AppleSessionTests.update(AppleSessionTests.rect(65535, 65535, 1, 1, -239) + [1, 2, 3, 0, 0x80])); let s = try XCTUnwrap(c.pointerShape)
        let n = RemoteDesktopView.cursor(s, scale: 1, colours: CGColorSpace(name: CGColorSpace.sRGB)!); XCTAssertLessThanOrEqual(n.hotSpot.x, n.image.size.width); XCTAssertEqual([s.hotX, s.hotY], [0, 0])
    }
    /// 9: a burst of `.pointer` events is one turn of main.
    func testABurstOfPointersIsOneTurn() throws {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 50), styleMask: .borderless, backing: .buffered, defer: false); w.isReleasedWhenClosed = false
        let v = RemoteDesktopView(frame: NSRect(x: 0, y: 0, width: 100, height: 50)); w.contentView = v
        let c = RFBClient(); try feed(c, RemoteTests.hello + [1, 1, 0, 0, 0, 0, 0, 8, 0, 4] + [UInt8](repeating: 0, count: 20)); v.link = RemoteLink(host: "", port: 0, engine: c); v.start()
        try feed(c, AppleSessionTests.update(AppleSessionTests.rect(0, 0, 512, 512, -239) + [UInt8](repeating: 255, count: 512 * 512 * 4 + 64 * 512)))
        let old = v.pointer; for _ in 0..<1000 { v.pointerArrived() }; XCTAssertTrue(v.pointer === old); turn(0.05); XCTAssertFalse(v.pointer === old); XCTAssertEqual(v.pointerTurns, 1)
    }
    func testAnOversizedVNCCopyIsStillACopy() throws {
        let c = RFBClient(); try feed(c, RemoteTests.hello + [1, 1, 0, 0, 0, 0, 0, 8, 0, 4] + [UInt8](repeating: 0, count: 20)); _ = c.takeOutput()
        var copied = 0; c.onCopied = { copied += 1 }; c.pointer(x: 1, y: 1, buttons: 1); c.pointer(x: 1, y: 1, buttons: 0)
        try feed(c, [3, 0, 0, 0, 0, 0, 0, 1, 65]); XCTAssertEqual(copied, 1)
        let n = 16 << 20 + 1; try feed(c, [3, 0, 0, 0] + [24, 16, 8, 0].map { UInt8(n >> $0 & 255) } + [UInt8](repeating: 65, count: n)); XCTAssertEqual(copied, 2, "nobody is told")
        _ = c.takeOutput(); XCTAssertTrue(c.offerClipboard("A") {}); XCTAssertNotEqual(c.takeOutput(), [], "the far clipboard no longer holds A")
    }
    /// Logged in, not encrypted: a huge clear message must not keep the link waiting for ever.
    func testAClearClipboardDoesNotStopTheEncryptionClock() throws {
        let m = AppleSessionTests.Mac(); try m.greet(); try m.proceed(); _ = m.c.takeOutput(); try m.tell(AppleSessionTests.Mac.hello()); XCTAssertTrue(m.c.mustEncrypt)
        try m.tell([3, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF, 1, 2, 3]); XCTAssertTrue(m.c.mustEncrypt)
    }
}
