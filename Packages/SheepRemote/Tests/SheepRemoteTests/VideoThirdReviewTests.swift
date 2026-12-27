import AppKit
import CoreVideo
import XCTest
@testable import SheepRemote
@testable import SheepRemoteCore

/// Third reading of High Performance.
@MainActor final class VideoThirdReviewTests: XCTestCase {
    nonisolated final class Box: @unchecked Sendable { let l = NSLock(); private var e: VideoFlow.End?, n = 0, s = [String: Int](); func end(_ x: VideoFlow.End) { l.withLock { e = x } }; var ended: VideoFlow.End? { l.withLock { e } }; func pic() { l.withLock { n += 1 } }; var pics: Int { l.withLock { n } }
        func set(_ k: String, _ v: Int) { l.withLock { s[k] = v } }; func get(_ k: String) -> Int { l.withLock { s[k] ?? 0 } } }
    static var port: UInt16 = UInt16.random(in: 20_000...50_000) & ~3
    /// A loopback TCP pair, a flow on it, and the Mac's two UDP sockets.
    nonisolated static func pair() -> (Int32, Int32) {
        let l = socket(AF_INET, SOCK_STREAM, 0); var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_addr.s_addr = inet_addr("127.0.0.1"); var n = socklen_t(16)
        withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = Darwin.bind(l, $0, 16); listen(l, 1); getsockname(l, $0, &n) } }
        let c = socket(AF_INET, SOCK_STREAM, 0); _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(c, $0, 16) } }
        let s = accept(l, nil, nil); close(l); return (c, s)
    }
    func flow(_ w: Int, _ h: Int, _ box: Box) throws -> (VideoFlow, MediaOffer, Int32, Int32) {
        Self.port += 4; let p = VideoFlow.Ports(sound: Self.port, picture: Self.port + 1, farSound: Self.port + 2, farPicture: Self.port + 3)
        let (c, s) = Self.pair(); defer { close(c); close(s) }; let o = try MediaOffer()
        let v = try XCTUnwrap(VideoFlow(tcp: c, plan: VideoPlan(number: 1, offer: o, width: w, height: h), ports: p, allowLoopback: true, onPicture: { box.pic() }, onEnd: { box.end($0) }))
        return (v, o, VideoTests.udp(p.farSound, to: p.sound), VideoTests.udp(p.farPicture, to: p.picture))
    }

    /// A screen that stood still for longer than `broken`, then one large picture that needs more than 200 packets, at 300 Mbit/s.
    func burst(still: Double, _ set: (VideoFlow) -> Void = { _ in }) throws -> (VideoFlow.End?, Int, Int) {
        let box = Box(), w = 1920, h = 1088, (v, o, snd, pic) = try flow(w, h, box); set(v); v.start(); defer { v.stop(); usleep(100_000); close(snd); close(pic) }
        let m = try MediaTests.Sender(down: o.pictureDown, up: o.pictureUp, strips: 1, numbers: false), so = try MediaTests.Sender(down: o.soundDown, up: o.soundUp, strips: 1, numbers: false, base: 99)
        let e = try XCTUnwrap(MediaTests.Encoder(w, h, full: true) ?? MediaTests.Encoder(w, h, full: false)); var t: UInt32 = 1, most = 0
        func picture(_ f: Int, key: Bool, pace: UInt32) throws {
            let b = MediaTests.buffer(w, h, e.full ? kCVPixelFormatType_444YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange); MediaTests.paint(b, f, row0: 0)
            if f == 2 { CVPixelBufferLockBaseAddress(b, []); let q = CVPixelBufferGetBaseAddressOfPlane(b, 0)!.assumingMemoryBound(to: UInt8.self), n = CVPixelBufferGetBytesPerRowOfPlane(b, 0) * h; var g = MediaTests.Dice(s: 4); for i in 0..<n { q[i] = UInt8(truncatingIfNeeded: g.next()) }; CVPixelBufferUnlockBaseAddress(b, []) }   // another window, full of detail
            let c = try XCTUnwrap(e.encode(b, f, key: key)), d = m.send(c.units, sets: c.sets, strip: 0, stamp: UInt32(f * 400)); most = max(most, d.count); var i = 0
            for x in d { _ = send(pic, x, x.count, 0); i += 1; if i % 10 == 0 { usleep(pace) } }
        }
        try picture(0, key: true, pace: 300); try picture(1, key: false, pace: 300); let w8 = Date() + 5; while box.pics < 2, Date() < w8 { usleep(10_000) }; let first = box.pics
        let until = Date() + still; while Date() < until, box.ended == nil { for (fd, r) in [(pic, m.report(t)), (snd, so.report(t))] { _ = send(fd, r, r.count, 0) }; t += 1; usleep(200_000) }
        XCTAssertNil(box.ended, "still screen"); XCTAssertEqual(v.lasted, v.enough < 60, "a still screen counts too"); most = 0; try picture(2, key: false, pace: 300); usleep(500_000)
        return (box.ended, box.pics - first, most)
    }
    func testALargePictureAfterAStillScreen() throws {
        let r = try burst(still: 3.5) { $0.broken = 3; $0.enough = 2 }; XCTAssertGreaterThan(r.2, 200); XCTAssertNil(r.0); XCTAssertEqual(r.1, 1)
    }
    func testControlTheSameAfterAShortStill() throws {
        let r = try burst(still: 4); XCTAssertNil(r.0); XCTAssertEqual(r.1, 1)
    }

    /// A disk whose file was pasted and wholly read cannot be ejected.
    func testThePastedFileIsClosedWhenItIsRead() throws {
        let p = NSTemporaryDirectory() + "revc-\(UUID().uuidString)"; try Data(repeating: 7, count: 100_000).write(to: URL(fileURLWithPath: p)); defer { unlink(p) }
        let real = String(cString: realpath(p, nil)), f = try XCTUnwrap(FileOffer.gather([p])); XCTAssertEqual(f.read(0, 0, 65536)?.count, 65536); XCTAssertEqual(f.read(0, 65536, 34464)?.count, 34464)
        func isOpen() -> Bool { var b = [CChar](repeating: 0, count: 1025); for fd in Int32(0)..<512 where fcntl(fd, F_GETPATH, &b) == 0 { if String(cString: b) == real { return true } }; return false }
        XCTAssertFalse(isOpen(), "still open after its last byte")
    }

    /// Shown again in the moment the video is being started.
    func testShownWhileTheVideoStarts() {
        let t = VideoTests(); VideoTests.nextPort += 4; let p = VideoFlow.Ports(sound: VideoTests.nextPort, picture: VideoTests.nextPort + 1, farSound: VideoTests.nextPort + 2, farPicture: VideoTests.nextPort + 3), notes = VideoTests.Notes()
        let port = RemoteTests().server { VideoTests.serve($0, .plays, p, notes) }, e = RFBClient(user: "nok", password: "p@ss", videoStrips: 1); e.group = AppleLoginTests.small
        let link = RemoteLink(host: "127.0.0.1", port: port, engine: e); link.videoPorts = p; link.videoOnLoopback = true; let once = Box(); _ = t
        link.onEvent = { [weak link] ev in
            switch ev {
            case .certificate: link?.trust()
            case .ready: link?.pause(true)
            case .picture: if once.get("x") == 0, e.videoPlan != nil { once.set("x", 1); link?.pause(false) }        // what main may do at any time
            default: break
            }
        }
        link.start(); defer { link.stop() }
        let until = Date() + 8; while Date() < until, link.video?.everShown != true { usleep(20_000) }
        XCTAssertEqual(notes.offered, 1); XCTAssertEqual(link.video?.everShown, true, "resting for good, \(once.get("x"))")
    }
    /// Video played, then the connection itself is lost: the tab must learn that video gets through from this Mac.
    func testAConnectionLostWithVideoSaysItHadWorked() {
        let t = VideoTests(), (l, v, notes, _, w) = t.connect(.drops); defer { l.stop(); w.close() }
        guard t.until(15, "pictures", { t.films(v, 10) }) else { return }
        t.until(10, "the end") { notes.has("ended") }
        XCTAssertTrue(l.videoWorked, "it showed \(v.films) pictures")
    }
}
