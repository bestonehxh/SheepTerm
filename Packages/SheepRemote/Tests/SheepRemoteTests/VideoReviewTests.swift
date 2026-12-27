import AppKit
import CoreVideo
import XCTest
@testable import SheepRemote
@testable import SheepRemoteCore

/// What a second reading of High Performance found: each of these failed before.
@MainActor final class VideoReviewTests: XCTestCase {
    typealias A = AppleSessionTests
    typealias Mac = AppleSessionTests.Mac
    typealias Notes = VideoTests.Notes
    enum Way { case still, stillNoReports, black, closes, deafSecond, plays, pictureDies, onlyReports, gap }

    nonisolated static func serve(_ s: Int32, _ way: Way, _ ports: VideoFlow.Ports, _ notes: Notes) {
        var b = [UInt8](repeating: 0, count: 1 << 16); let mac = Mac(); var w = 640, h = 352
        func put(_ d: [UInt8]) { var at = 0; while at < d.count { let n = d[at...].withUnsafeBytes { write(s, $0.baseAddress!, $0.count) }; if n <= 0 { return }; at += n } }
        func get() -> [UInt8] { let n = read(s, &b, b.count); return n > 0 ? Array(b[..<n]) : [] }
        put(Mac.greeting); _ = read(s, &b, 12); put([1, 33])
        while true { let d = get(); if d.isEmpty { return }; if d == [0xC1] { break }; if let r = try? mac.login.hear(d) { put(r) } }
        put(Mac.hello(w: 8, h: 4)); usleep(50_000); _ = get()
        guard let k = try? mac.keys() else { return }; put(k)
        let color: [UInt8] = way == .black ? [0, 0, 0, 0] : A.green
        func screen() { put(try! mac.out!.seal(A.update(A.layout(w, h)) + A.update(A.rect(0, 0, 16, 16, 0) + (0..<256).flatMap { _ in color }))) }
        var clear = 8, udp: [Int32] = [], sender: MediaTests.Sender?, sound: MediaTests.Sender?, encoder: MediaTests.Encoder?, frame = 0, key = true, offers = 0, t: UInt32 = 0
        defer { udp.forEach { close($0) } }
        _ = fcntl(s, F_SETFL, O_NONBLOCK); screen()
        while true {
            let n = read(s, &b, b.count); if n == 0 { return }
            var hangUp = false
            if n > 0 {
                var d = Array(b[..<n]); let drop = min(clear, d.count); clear -= drop; d.removeFirst(drop)
                try? mac.into!.open(d) { m in
                    guard m.first == 0x1C else { return }
                    offers += 1; notes.offer(); let a = Int(m[10]) << 8 | Int(m[11])
                    if way == .closes { hangUp = true; return }
                    if way == .deafSecond, offers == 2 { return }
                    if udp.isEmpty { udp = [VideoTests.udp(ports.farSound, to: ports.sound), VideoTests.udp(ports.farPicture, to: ports.picture)] }
                    sender = try? .init(down: Array(m[(174 + a)..<(220 + a)]), up: Array(m[(128 + a)..<(174 + a)]), strips: 1, numbers: false)
                    sound = try? .init(down: Array(m[82..<128]), up: Array(m[36..<82]), strips: 1, numbers: false, base: 99)
                    encoder = .init(w, h, full: true) ?? .init(w, h, full: false); key = true
                }
            }
            if hangUp { return }
            guard let e = encoder, let m = sender, let so = sound else { usleep(2000); continue }
            t += 1
            if way == .gap, frame == 20 { usleep(2_500_000); for _ in 0..<4 { let sd = so.report(t); t += 1; _ = send(udp[0], sd, sd.count, 0); usleep(5000) } }
            let sd = so.report(t); _ = send(udp[0], sd, sd.count, 0)
            if way == .onlyReports { let r = m.report(t); _ = send(udp[1], r, r.count, 0); while true { let n = recv(udp[1], &b, b.count, 0); if n <= 0 { break }; if m.asks(Array(b[..<n])) { notes.say("asked") } }; usleep(5000); continue }
            if way == .still || way == .stillNoReports || way == .pictureDies, frame >= 20 {
                if way == .still { let r = m.report(t); _ = send(udp[1], r, r.count, 0) }
                while recv(udp[1], &b, b.count, 0) > 0 {}; usleep(8000); continue
            }
            let p = MediaTests.buffer(w, h, e.full ? kCVPixelFormatType_444YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange); MediaTests.paint(p, frame, row0: 0)
            guard let c = e.encode(p, frame, key: key) else { return }
            for d in m.send(c.units, sets: c.sets, strip: 0, stamp: UInt32(frame * 400)) { _ = send(udp[1], d, d.count, 0) }
            key = false; frame += 1
            while true { let n = recv(udp[1], &b, b.count, 0); if n <= 0 { break }; if m.asks(Array(b[..<n])) { key = true } }
            if way == .deafSecond, frame == 20 { w = 800; h = 448; encoder = nil; sender = nil; screen() }
            usleep(12_000)
        }
    }
    static var nextPort: UInt16 = UInt16.random(in: 20_000...50_000) & ~3
    func connect(_ way: Way, _ set: @escaping (VideoFlow) -> Void = { _ in }, extra: AnyObject? = nil) -> (RemoteLink, RemoteDesktopView, Notes, NSWindow) {
        Self.nextPort += 4; let p = VideoFlow.Ports(sound: Self.nextPort, picture: Self.nextPort + 1, farSound: Self.nextPort + 2, farPicture: Self.nextPort + 3), notes = Notes()
        let port = RemoteTests().server { Self.serve($0, way, p, notes) }
        let e = RFBClient(user: "nok", password: "p@ss", videoStrips: 1); e.group = AppleLoginTests.small
        let link = RemoteLink(host: "127.0.0.1", port: port, engine: e); link.videoPorts = p; link.videoOnLoopback = true; link.videoSetUp = set
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 220), styleMask: .borderless, backing: .buffered, defer: false); w.isReleasedWhenClosed = false
        let v = RemoteDesktopView(frame: NSRect(x: 0, y: 0, width: 400, height: 220)); w.contentView = v; v.link = link
        nonisolated(unsafe) let extra = extra
        link.onEvent = { [weak link] ev in
            _ = extra
            switch ev {
            case .certificate: link?.trust()
            case .picture: v.pictureArrived()
            case .shown: notes.say("shown"); DispatchQueue.main.async { v.start() }
            case .ended(let why, _): notes.say("ended \(why)")
            default: break
            }
        }
        link.start(); return (link, v, notes, w)
    }
    func turn(_ seconds: Double, _ f: () -> Bool = { false }) -> Double { let t = Date(); while Date().timeIntervalSince(t) < seconds { if f() { break }; RunLoop.main.run(until: Date() + 0.01) }; return Date().timeIntervalSince(t) }

    /// Still screen, reports go on: must stay.
    func testStillScreenWithReports() {
        let (l, v, notes, w) = connect(.still) { $0.broken = 1 }; defer { l.stop(); w.close() }
        _ = turn(15) { v.tick(); return v.films >= 15 }
        let t = turn(12) { notes.has("ended") }
        XCTAssertFalse(notes.has("ended"), "ended after \(t) s of a still screen: \(notes.last) \(String(describing: l.videoEnd))")
    }
    func testStillScreenWithoutPictureReports() {   // control, and: the picture's flow alone is dead
        let (l, v, notes, w) = connect(.pictureDies) { $0.broken = 1 }; defer { l.stop(); w.close() }
        _ = turn(15) { v.tick(); return v.films >= 15 }; _ = turn(14) { notes.has("ended") }
        XCTAssertTrue(notes.has("ended"), "the picture flow has been dead for 14 s, nothing noticed")
    }
    /// Nothing at all from the network for longer than `broken`, then it is back, the sound first.
    func testAGapLongerThanBroken() {
        let (l, v, notes, w) = connect(.gap) { $0.broken = 1; $0.silence = 0.5 }; defer { l.stop(); w.close() }
        _ = turn(15) { v.tick(); return v.films >= 10 }; _ = turn(6) { notes.has("ended") }
        XCTAssertFalse(notes.has("ended"), "\(String(describing: l.videoEnd)) though the network is back")
    }
    func testBlackFirstPicture() {
        let (l, v, notes, w) = connect(.black); defer { l.stop(); w.close() }
        _ = turn(15) { l.video?.everShown == true }; let t = turn(12) { notes.has("shown") }; _ = v
        XCTAssertLessThan(t, 1, "video plays, the desktop is shown only \(t) s later")
    }
    func testMacHangsUpOnTheOffer() {
        let (l, _, notes, w) = connect(.closes); defer { l.stop(); w.close() }
        _ = turn(15) { notes.has("ended") }; XCTAssertNotNil(l.videoEnd, "nothing says that the video was the reason"); XCTAssertTrue(l.videoCutOff, "a line that was cut is taken for a closed way")
    }
    func testNetworkGapAtAResize() {
        let (l, v, notes, w) = connect(.deafSecond); defer { l.stop(); w.close() }
        _ = turn(15) { v.tick(); return v.films >= 10 }; _ = turn(12) { notes.has("ended") }
        XCTAssertEqual(notes.offered, 2); XCTAssertTrue(l.videoWorked); XCTAssertNotEqual(l.videoEnd, .blocked, "a path that had carried video is called blocked")
    }
    func testOnlyReportsNoKeyRequest() {
        let (l, _, notes, w) = connect(.onlyReports); defer { l.stop(); w.close() }
        _ = turn(8) { notes.has("asked") }; XCTAssertTrue(notes.has("asked"), "never asked")
    }
    nonisolated final class Probe { let f: @Sendable (Bool) -> Void; init(_ f: @escaping @Sendable (Bool) -> Void) { self.f = f }; deinit { f(Thread.isMainThread) } }
    nonisolated final class Count: @unchecked Sendable { let l = NSLock(); var main = 0, off = 0; func add(_ m: Bool) { l.withLock { if m { main += 1 } else { off += 1 } } } }
    /// Who lets go of the event closure (and so of the view) last?
    func testTheViewGoesOnMain() {
        let c = Count()
        for i in 0..<6 {
            autoreleasepool {
                let (l, v, _, w) = connect(.plays, extra: Probe { c.add($0) })
                _ = turn(15) { v.tick(); return v.films >= 3 + i % 3 }
                l.stop(); v.stop(); v.link = nil; w.contentView = nil; w.close()
            }
            _ = turn(0.5)
        }
        XCTAssertEqual(c.off, 0)
    }
    /// The same without video.
    func testTheViewGoesOnMainControl() {
        let c = Count()
        for _ in 0..<4 {
            autoreleasepool {
                let (l, v, n, w) = connect(.plays, extra: Probe { c.add($0) }); l.videoOnLoopback = false
                _ = turn(15) { n.has("shown") }; _ = turn(0.1); XCTAssertNil(l.video)
                l.stop(); v.stop(); v.link = nil; w.contentView = nil; w.close()
            }
            _ = turn(0.5)
        }
        XCTAssertEqual(c.off, 0)
    }
    /// Section 27: a display that slept and woke: same layout, then the announcement of the ports.
    func testAWokenDisplayGetsAnOffer() throws {
        let m = Mac(strips: 1); try m.start(); _ = try m.heard()
        try m.say(A.update(A.layout(8, 4))); try m.say(A.update(A.rect(0, 0, 1, 1, 0) + A.green)); XCTAssertEqual(m.c.videoPlan?.number, 1); m.c.offerVideo(); _ = try m.heard()
        try m.say([0x14, 0, 0, 4, 0, 1, 0, 5]); try m.say([0x14, 0, 0, 4, 0, 1, 0, 6])
        let ports = A.hex("0024 0001 0001 00000000 170c 00000001 170d 00000001") + [UInt8](repeating: 0, count: 16)
        try m.say(A.update(A.layout(8, 4), A.rect(0, 0, 0, 0, 1010) + ports))
        XCTAssertEqual(m.c.videoPlan?.number, 2, "no new offer: the picture stands still")
    }
    /// The first picture and a new layout in one read.
    func testLayoutBetweenPlanAndOffer() throws {
        let m = Mac(strips: 1); try m.start(); _ = try m.heard()
        try m.tell(m.out!.seal(A.update(A.layout(8, 4))) + m.out!.seal(A.update(A.rect(0, 0, 1, 1, 0) + A.green)) + m.out!.seal(A.update(A.layout(16, 8))))
        m.c.offerVideo(); XCTAssertEqual(m.c.fb.width, 16); XCTAssertEqual(m.c.videoPlan?.width, 16, "the offer that goes out is for the old size")
        try m.say(A.update(A.layout(16, 8))); XCTAssertEqual(m.c.videoPlan?.width, 16)
    }
    /// Late ports after a wake still ask for an offer, once.
    func testLatePortsAfterAWake() throws {
        let m = Mac(strips: 1); var t = 5.0; m.c.clock = { t }; try m.start(); try m.say(A.update(A.layout(8, 4))); try m.say(A.update(A.rect(0, 0, 1, 1, 0) + A.green)); m.c.offerVideo()
        try m.say([0x14, 0, 0, 4, 0, 1, 0, 5]); try m.say([0x14, 0, 0, 4, 0, 1, 0, 6]); t += 3.2; m.c.videoTurn(); XCTAssertEqual(m.c.videoPlan?.number, 1)
        let ports = A.update(A.rect(0, 0, 0, 0, 1010) + A.hex("0024 0001 0001 00000000 170c 00000001 170d 00000001") + [UInt8](repeating: 0, count: 16))
        try m.say(ports); XCTAssertEqual(m.c.videoPlan?.number, 2); try m.say(ports); XCTAssertEqual(m.c.videoPlan?.number, 2)
    }
    func testWhatCostsTheDecoder() { XCTAssertEqual([-12903, -12911, -17691, -12909, 0].map { VideoDecoder.fatal($0) }, [true, true, true, false, false]) }
}
