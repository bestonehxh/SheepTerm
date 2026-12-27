import AppKit
import XCTest
@testable import SheepRemote
@testable import SheepRemoteCore

/// What the sixth reading found in the link and the picture: each of these failed before.
@MainActor final class RoundSixTests: XCTestCase {
    func turn(_ s: Double) { RunLoop.main.run(until: Date() + s) }
    final class Said: @unchecked Sendable { private let l = NSLock(); private var a: [String] = []; func say(_ s: String) { l.withLock { a.append(s) } }; var all: [String] { l.withLock { a } } }

    /// The painter only tries the lock. Held while rectangles were unpacked, a moving picture was shown a few times a second.
    func testUnpackingDoesNotHoldThePicture() throws {
        func bitmap(_ bpp: UInt8, _ px: [UInt8]) -> [UInt8] {
            let d: [UInt8] = [1, 0, 1, 0, 2, 0, 2, 0, 9, 0, 9, 0, 8, 0, 8, 0, bpp, 0, 1, 4, UInt8(px.count & 255), UInt8(px.count >> 8)] + px, n = d.count + 6
            return [0, 0x80 | UInt8(n >> 8), UInt8(n & 255), 1, UInt8(d.count & 255), UInt8(d.count >> 8)] + d
        }
        // Cut short: the decoder has to work to find out, and needs nothing of the picture for it.
        for (bpp, bytes) in [(UInt8(32), [0x10, 0x20, 1, 2, 0]), (16, [0x64, 0])] as [(UInt8, [UInt8])] {
            nonisolated(unsafe) let c = try RemoteTests().session(); let said = Said(), done = expectation(description: "\(bpp)")
            c.lock.lock()
            Thread { do { try bitmap(bpp, bytes).withUnsafeBufferPointer { try c.feed($0) }; said.say("taken") } catch { said.say("\(error)") }; done.fulfill() }.start()
            let r = XCTWaiter().wait(for: [done], timeout: 3); c.lock.unlock()
            XCTAssertEqual(r, .completed, "\(bpp) bpp: it waited for the painter"); XCTAssertFalse(said.all.contains("taken"))
        }
        // How often a painter gets in while a large picture is unpacked again and again.
        let w = 1920, h = 1080, fb = Framebuffer(width: w, height: h), lock = NSLock(); nonisolated(unsafe) var going = true
        let row: [UInt8] = (0..<w).flatMap { i in i % 15 == 0 ? [0xF0] + (0..<15).map { UInt8((i + $0) & 255) } : [] }, rle = [UInt8(0x30)] + (0..<3).flatMap { _ in (0..<h).flatMap { _ in row } }
        nonisolated(unsafe) var error: Error?, rounds = 0; let ended = expectation(description: "decoder")
        Thread { var s: [UInt8] = []; while going, error == nil { do { try Planar.decode(rle, 0, rle.count, w: w, h: h, visible: Rect(0, 0, w, h), into: fb, under: lock, scratch: &s); rounds += 1 } catch let e { error = e } }; ended.fulfill() }.start()
        usleep(300_000); var got = 0; for _ in 0..<100 { if lock.try() { got += 1; lock.unlock() }; usleep(5_000) }; going = false; wait(for: [ended], timeout: 10)
        XCTAssertNil(error); XCTAssertGreaterThan(rounds, 0); XCTAssertGreaterThan(got, 25, "of 100 tries"); print("    painter got in \(got) of 100, \(rounds) pictures")
    }
    /// A new pointer while the decoder holds the picture: main goes on, and the pointer comes right after.
    func testThePointerWaitsForNobody() throws {
        let v = RemoteDesktopView(frame: NSRect(x: 0, y: 0, width: 300, height: 200)); nonisolated(unsafe) let c = try ViewTests().desktop()
        v.link = RemoteLink(host: "", port: 0, engine: c); v.start()
        let held = expectation(description: "held"), t = Date(); Thread { c.lock.lock(); held.fulfill(); usleep(600_000); c.lock.unlock() }.start(); wait(for: [held], timeout: 2)
        v.pointerChanged(); v.pointerChanged(); XCTAssertLessThan(Date().timeIntervalSince(t), 0.3, "main waited"); turn(0.8)
        let n = v.pointerReads; v.pointerChanged(); XCTAssertGreaterThan(n, 1, "never looked again"); XCTAssertEqual(v.pointerReads, n + 1, "and no more than needed")
    }
    /// The Mac is on another network: said at once, and the watcher goes with the connection.
    func testAnotherNetworkEndsIt() {
        let said = Said(), ended = expectation(description: "ended"), stopped = expectation(description: "stopped"), port = RemoteTests().server { s in write(s, RemoteTests.hello + [1, 2] + [UInt8](repeating: 1, count: 16), 30); sleep(5) }
        let l = RemoteLink(host: "127.0.0.1", port: port, engine: RFBClient()); nonisolated(unsafe) var why: String?; let lock = NSLock()
        l.onSocket = { fd, wake in
            var a = sockaddr_storage(), n = socklen_t(MemoryLayout<sockaddr_storage>.size); let ok = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &n) } }
            said.say("socket \(ok)")
            var drop: Int32 = 0, m = socklen_t(4); getsockopt(fd, IPPROTO_TCP, TCP_RXT_CONNDROPTIME, &drop, &m); said.say("drops after \(drop)")
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) { lock.withLock { why = "network changed" }; var b: UInt8 = 0; write(wake, &b, 1) }
            return .init(lost: { lock.withLock { why } }, stop: { stopped.fulfill() })
        }
        l.onEvent = { if case .ended(let w, false) = $0 { said.say(w); ended.fulfill() } }; l.start(); wait(for: [ended, stopped], timeout: 3); XCTAssertEqual(said.all, ["socket 0", "drops after 60", "network changed"])
    }
    /// A tab out of sight for long keeps the picture on its layer and no other surface.
    func testAHiddenTabGivesItsSurfacesBack() throws {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: .borderless, backing: .buffered, defer: false); w.isReleasedWhenClosed = false
        let v = RemoteDesktopView(frame: NSRect(x: 0, y: 0, width: 300, height: 200)); w.contentView!.addSubview(v); v.onScreen = { _ in true }; v.restAfter = 0.2
        let c = try ViewTests().desktop(); v.link = RemoteLink(host: "", port: 0, engine: c); v.start()
        func picture(_ x: UInt8) throws { let b: [UInt8] = [0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0, 1, 0, 0, 0, 0, x, x, x, 0]; try b.withUnsafeBufferPointer { try c.feed($0) }; v.pictureArrived(); turn(0.03); v.tick() }
        func shown() -> UInt32 { let s = v.shown!; s.lock(options: .readOnly, seed: nil); defer { s.unlock(options: .readOnly, seed: nil) }; return s.baseAddress.load(as: UInt32.self) & 0xFF }
        try picture(1); try picture(2); try picture(3); XCTAssertGreaterThan(v.surfaces, 1); v.isHidden = true; turn(0.1); XCTAssertGreaterThan(v.surfaces, 1, "not for a look at another tab")
        turn(0.3); XCTAssertEqual(v.surfaces, 1); XCTAssertEqual(shown(), 3); v.isHidden = false; XCTAssertEqual(shown(), 3, "there at once"); try picture(4); XCTAssertEqual(shown(), 4)
    }
}
