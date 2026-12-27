import AppKit
import CoreVideo
import XCTest
@testable import SheepRemote
@testable import SheepRemoteCore

/// High Performance over real sockets: a Mac of our own that logs us in, encrypts, takes the offer and sends its screen as HEVC
/// made by VideoToolbox. Only the port numbers of the two ends differ, because both are this machine.
@MainActor final class VideoTests: XCTestCase {
    typealias A = AppleSessionTests
    typealias Mac = AppleSessionTests.Mac

    nonisolated final class Notes: @unchecked Sendable {
        private let l = NSLock(); private var offers = 0, words: [String] = [], quiet = false, alive = 0, knocks = 0
        func offer() { l.withLock { offers += 1 } }; var offered: Int { l.withLock { offers } }
        func say(_ s: String) { l.withLock { words.append(s) } }; func has(_ s: String) -> Bool { l.withLock { words.contains { $0.hasPrefix(s) } } }; var last: String { l.withLock { words.last ?? "" } }
        func hush(signs: Bool) { l.withLock { quiet = true; speaks = signs } }; func go() { l.withLock { quiet = false } }; var hushed: Bool { l.withLock { quiet } }; var signs: Bool { l.withLock { speaks } }; private var speaks = false
    }
    enum Way { case plays, refuses, deaf, rubbish, fourStrips, resizes, sleeps, drops }

    nonisolated static func udp(_ port: UInt16, to far: UInt16) -> Int32 {
        let fd = socket(AF_INET, SOCK_DGRAM, 0); var v: Int32 = 1 << 20; setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &v, 4); _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        func at(_ p: UInt16, _ f: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 { var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_addr.s_addr = inet_addr("127.0.0.1"); a.sin_port = p.bigEndian; return withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { f($0, 16) } } }
        guard at(port, { Darwin.bind(fd, $0, $1) }) == 0, at(far, { Darwin.connect(fd, $0, $1) }) == 0 else { close(fd); return -1 }
        return fd
    }
    /// The far side of a whole session, on the server's thread.
    nonisolated static func serve(_ s: Int32, _ way: Way, _ ports: VideoFlow.Ports, _ notes: Notes) {
        var b = [UInt8](repeating: 0, count: 1 << 16); let mac = Mac(); var w = 640, h = 352
        func put(_ d: [UInt8]) { var at = 0; while at < d.count { let n = d[at...].withUnsafeBytes { write(s, $0.baseAddress!, $0.count) }; if n <= 0 { return }; at += n } }
        func get() -> [UInt8] { let n = read(s, &b, b.count); return n > 0 ? Array(b[..<n]) : [] }
        put(Mac.greeting); _ = read(s, &b, 12); put([1, 33])
        while true { let d = get(); if d.isEmpty { return }; if d == [0xC1] { break }; if let r = try? mac.login.hear(d) { put(r) } }
        put(Mac.hello(w: 8, h: 4)); usleep(50_000); _ = get()
        guard let k = try? mac.keys() else { return }; put(k)
        func screen() { put(try! mac.out!.seal(A.update(A.layout(w, h)) + A.update(A.rect(0, 0, 16, 16, 0) + (0..<256).flatMap { _ in A.green }))) }
        var clear = 8, udp: [Int32] = [], sender: MediaTests.Sender?, sound: SRTP?, encoder: MediaTests.Encoder?, frame = 0, key = true, strips = way == .fourStrips ? 4 : 1
        defer { udp.forEach { close($0) } }
        _ = fcntl(s, F_SETFL, O_NONBLOCK); screen()
        while true {
            let n = read(s, &b, b.count); if n == 0 { return }
            if n > 0 {
                var d = Array(b[..<n]); let drop = min(clear, d.count); clear -= drop; d.removeFirst(drop)
                try? mac.into!.open(d) { m in
                    if m.first == 0x12 { return }; if m.first == 3 { notes.say("request") }
                    guard m.first == 0x1C else { return }
                    notes.offer(); let a = Int(m[10]) << 8 | Int(m[11])
                    if way == .refuses { put(try! mac.out!.seal(A.update(A.rect(0, 0, 0, 0, 1010) + A.hex("000e 0003 0001") + [UInt8](repeating: 0, count: 10)))); return }
                    if way == .deaf { return }
                    if udp.isEmpty { udp = [Self.udp(ports.farSound, to: ports.sound), Self.udp(ports.farPicture, to: ports.picture)] }
                    sender = try? .init(down: Array(m[(174 + a)..<(220 + a)]), up: Array(m[(128 + a)..<(174 + a)]), strips: strips, numbers: strips > 1); sender?.plain = way == .rubbish; sender?.strict = notes.offered == 1   // a report under the old keys may be on its way
                    encoder = .init(w, h / strips, full: true) ?? .init(w, h / strips, full: false); key = true; _ = sound
                }
            }
            if notes.hushed { if notes.signs { put(try! mac.out!.seal([0x14, 0, 0, 4, 0, 1, 0, 4])) }; usleep(100_000); continue }
            guard let e = encoder, let m = sender else { usleep(2000); continue }
            for k in 0..<strips {
                let p = MediaTests.buffer(w, h / strips, e.full ? kCVPixelFormatType_444YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange); MediaTests.paint(p, frame, row0: k * h / strips)
                guard let c = e.encode(p, frame * strips + k, key: key && k == 0) else { return }
                for d in m.send(c.units, sets: c.sets, strip: k, stamp: UInt32(frame * 400)) { _ = send(udp[1], d, d.count, 0) }
            }
            key = false; frame += 1; if way == .drops, frame == 60 { return }; if way == .rubbish { _ = sound }
            while true { let n = recv(udp[1], &b, b.count, 0); if n <= 0 { break }; if way != .rubbish, m.asks(Array(b[..<n])) { key = true } }
            if way == .sleeps, frame == 20 {
                // Dark for longer than the silence we bear; awake again it ends the video and names its ports.
                func say(_ n: UInt8) { put(try! mac.out!.seal([0x14, 0, 0, 4, 0, 1, 0, n])) }
                func ready() { put(try! mac.out!.seal(A.update(A.rect(0, 0, 0, 0, 1010) + A.hex("0024 0001 0001 00000000 170c 00000001 170d 00000001") + [UInt8](repeating: 0, count: 16)))) }
                ready(); say(5); for _ in 0..<8 { usleep(200_000); say(4) }
                say(6); encoder = nil; sender = nil; usleep(200_000); screen(); ready(); ready()
            }
            if way == .resizes, frame == 20 { w = 800; h = 448; encoder = nil; sender = nil; screen() }
            usleep(12_000)
        }
    }
    static var nextPort: UInt16 = UInt16.random(in: 20_000...50_000) & ~3
    func connect(_ way: Way, strips: Int = 1, _ set: @escaping (VideoFlow) -> Void = { _ in }) -> (RemoteLink, RemoteDesktopView, Notes, VideoFlow.Ports, NSWindow) {
        Self.nextPort += 4; let p = VideoFlow.Ports(sound: Self.nextPort, picture: Self.nextPort + 1, farSound: Self.nextPort + 2, farPicture: Self.nextPort + 3), notes = Notes()
        let port = RemoteTests().server { Self.serve($0, way, p, notes) }
        let e = RFBClient(user: "nok", password: "p@ss", videoStrips: strips); e.group = AppleLoginTests.small
        let link = RemoteLink(host: "127.0.0.1", port: port, engine: e); link.videoPorts = p; link.videoOnLoopback = true; link.videoSetUp = set
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 220), styleMask: .borderless, backing: .buffered, defer: false); w.isReleasedWhenClosed = false
        let v = RemoteDesktopView(frame: NSRect(x: 0, y: 0, width: 400, height: 220)); w.contentView = v; v.link = link
        link.onEvent = { [weak link] ev in
            switch ev {
            case .certificate: link?.trust()
            case .picture: v.pictureArrived()
            case .shown: notes.say("shown"); DispatchQueue.main.async { v.start() }
            case .ended(let why, _): notes.say("ended \(why)")
            default: break
            }
        }
        link.start(); return (link, v, notes, p, w)
    }
    @discardableResult func until(_ seconds: Double, _ what: String, line: UInt = #line, _ f: () -> Bool) -> Bool {
        let t = Date(); while Date().timeIntervalSince(t) < seconds { if f() { return true }; RunLoop.main.run(until: Date() + 0.01) }
        XCTFail("\(what) did not come", line: line); return false
    }
    func films(_ v: RemoteDesktopView, _ n: Int) -> Bool { v.tick(); return v.films >= n }

    func testPicturesOverRealSockets() {
        let (l, v, notes, _, w) = connect(.plays) { $0.silence = 1; $0.signGap = 0.2 }; defer { l.stop(); w.close() }
        guard until(15, "pictures", { self.films(v, 20) }) else { return print("last:", notes.last) }
        XCTAssertEqual(notes.offered, 1); XCTAssertEqual(v.desktopSize.width, 640); XCTAssertEqual(v.desktopSize.height, 352)
        XCTAssertNotNil(v.shownVideo); XCTAssertEqual(l.video?.everShown, true); XCTAssertNil(l.videoEnd)
        // Behind another tab nothing is decoded; back again, a whole picture comes and it goes on.
        l.pause(true); until(3, "rest") { let a = v.films; RunLoop.main.run(until: Date() + 0.3); v.tick(); return v.films == a }
        let a = v.films; l.pause(false); until(5, "pictures after the rest") { self.films(v, a + 10) }; XCTAssertNil(l.videoEnd)
        // The network goes: the end says so, and that it had worked.
        notes.hush(signs: false); let c = v.films; RunLoop.main.run(until: Date() + 1.5); XCTAssertFalse(notes.has("ended"), "nothing came at all: the network, not the video"); notes.go(); until(5, "on again by itself") { self.films(v, c + 5) }
        notes.hush(signs: true); until(9, "the end") { notes.has("ended") }; XCTAssertEqual(l.videoEnd, .stopped); XCTAssertTrue(l.videoWorked)
    }
    func testFourStripsAreOnePicture() {
        let (l, v, _, _, w) = connect(.fourStrips, strips: 4); defer { l.stop(); w.close() }
        guard until(15, "pictures", { self.films(v, 10) }) else { return }
        XCTAssertEqual(v.stripFrames.count, 4); XCTAssertEqual(v.desktopSize.height, 352); let f = v.stripFrames
        for i in 1..<4 { XCTAssertEqual(f[i].minY, f[i - 1].maxY, accuracy: 0.01) }; XCTAssertEqual(f[3].maxY, 220, accuracy: 0.5)
    }
    func testAnotherSizeIsAnotherOffer() {
        let (l, v, notes, _, w) = connect(.resizes); defer { l.stop(); w.close() }
        guard until(20, "the larger pictures", { v.tick(); return v.desktopSize.width == 800 && v.films > 30 }) else { return print("last:", notes.last, v.films, v.desktopSize) }
        XCTAssertEqual(notes.offered, 2); XCTAssertNil(l.videoEnd)
    }
    func testASleepingDisplayIsNoFault() {
        let (l, v, notes, _, w) = connect(.sleeps) { $0.silence = 0.6; $0.signGap = 0.1 }; defer { l.stop(); w.close() }
        guard until(20, "pictures after the wake", { self.films(v, 40) }) else { return print("last:", notes.last, v.films) }
        XCTAssertEqual(notes.offered, 2, "one offer for the wake, however often the ports are named"); XCTAssertNil(l.videoEnd)
    }
    /// Awake, and the Mac asks for nothing: after 3 s things are as they were.
    func testAWakeWithoutAQuestion() throws {
        let m = Mac(strips: 1); var t = 10.0; m.c.clock = { t }; try m.start(); try m.say(A.update(A.layout(8, 4))); try m.say(A.update(A.rect(0, 0, 1, 1, 0) + A.green))
        XCTAssertEqual(m.c.videoPlan?.number, 1); m.c.offerVideo(); func note(_ n: UInt8) throws { try m.say([0x14, 0, 0, 4, 0, 1, 0, n]) }
        try note(5); XCTAssertTrue(m.c.videoSleeps); try m.say(A.update(A.layout(16, 8))); XCTAssertEqual(m.c.videoPlan?.number, 1, "nothing is offered in the dark")
        try note(6); m.c.videoTurn(); XCTAssertTrue(m.c.videoSleeps); t += 3.1; m.c.videoTurn(); XCTAssertFalse(m.c.videoSleeps); XCTAssertEqual(m.c.videoPlan?.number, 2); XCTAssertEqual(m.c.videoPlan?.width, 16)
    }
    func testNoAnswerARefusalAndForgeries() {
        for (way, shorter) in [(Way.refuses, false), (.deaf, true), (.rubbish, true)] {
            let (l, v, notes, _, w) = connect(way) { if shorter { $0.deaf = 1; $0.firstWait = 1 } }; defer { l.stop(); w.close() }
            until(12, "\(way): the end") { notes.has("ended") }; XCTAssertEqual(l.videoEnd, .blocked, "\(way)"); XCTAssertFalse(l.videoCutOff, "\(way)"); XCTAssertFalse(l.videoWorked); XCTAssertEqual(v.films, 0); XCTAssertEqual(notes.offered, 1)
        }
    }
    /// The ports are taken, or the far end is this Mac (a tunnel): the session goes on as it was, without an offer.
    func testWithoutSocketsNothingIsOffered() {
        let (l, _, notes, _, w) = connect(.plays); l.videoOnLoopback = false; defer { l.stop(); w.close() }
        until(10, "the desktop") { notes.has("shown") }; RunLoop.main.run(until: Date() + 0.5); XCTAssertEqual(notes.offered, 0); XCTAssertNil(l.video); XCTAssertFalse(notes.has("ended"))
        func a(_ s: String, _ f: Int32) -> sockaddr_storage { var o = sockaddr_storage(); o.ss_family = sa_family_t(f); withUnsafeMutableBytes(of: &o) { _ = inet_pton(f, s, $0.baseAddress! + (f == AF_INET ? 4 : 8)) }; return o }
        for (s, f, yes) in [("127.0.0.1", AF_INET, true), ("127.9.0.1", AF_INET, true), ("10.0.0.1", AF_INET, false), ("::1", AF_INET6, true), ("::ffff:127.0.0.1", AF_INET6, true), ("::ffff:10.0.0.1", AF_INET6, false), ("fe80::1", AF_INET6, false)] { XCTAssertEqual(VideoFlow.isLoopback(a(s, f)), yes, s) }
    }
    func testNothingIsOfferedWithoutTheEncryptedSessionOrWish() throws {
        let m = Mac(); try m.start(); try m.say(A.update(A.layout(8, 4))); try m.say(A.update(A.rect(0, 0, 1, 1, 0) + A.green)); XCTAssertNil(m.c.videoPlan, "strips 0")
        let c = RFBClient(videoStrips: 1); try (Mac.greeting + [1, 1, 0, 0, 0, 0, 0, 8, 0, 4] + [UInt8](repeating: 0, count: 20) + A.update(A.rect(0, 0, 1, 1, 0) + A.green)).withUnsafeBufferPointer { try c.feed($0) }; XCTAssertNil(c.videoPlan)
    }
}
