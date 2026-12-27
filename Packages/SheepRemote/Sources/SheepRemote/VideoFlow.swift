import CoreMedia
import CoreVideo
import Darwin
import Foundation
import SheepRemoteCore
import VideoToolbox

/// One picture of a High Performance session as the decoder made it: full colour, on the graphics chip, never copied.
public struct VideoPicture: @unchecked Sendable {
    /// The whole screen, or its strips from top to bottom.
    public let strips: [CVPixelBuffer]
    /// What of them is the screen: the last strip hangs over the edge.
    public let width, height: Int
}

/// A Mac's screen as video: the two UDP sockets, their own thread, and the decoder. The sound's packets are only counted; they show
/// that the network is there while the screen stands still.
public final class VideoFlow: @unchecked Sendable {
    /// Why it ended. After it the Mac sends no other pictures in this connection.
    public enum End: Equatable, Sendable { case blocked, unreadable, stopped }
    /// Both ends use the same two numbers; only the tests have both on one machine.
    struct Ports { var sound: UInt16 = 5900, picture: UInt16 = 5901, farSound: UInt16 = 5900, farPicture: UInt16 = 5901 }
    /// Seconds: until anything at all comes; for the first picture of an offer; without a word from the Mac; of pictures that cannot be shown.
    var deaf = 8.0, firstWait = 10.0, silence = 5.0, broken = 10.0, gone = 60.0, enough = 60.0

    private let lock = NSLock()
    private var newest: VideoPicture?, next: VideoPlan?, stopped = false, resting = false, shown = 0, ever = false
    private var fds: [Int32], pipe: [Int32] = [-1, -1]
    /// It may hold the view: let go of on main.
    private var onPicture: (@Sendable () -> Void)?
    private final class Held { let f: (@Sendable () -> Void)?; init(_ f: (@Sendable () -> Void)?) { self.f = f } }
    /// The first picture of all is out.
    var onFirst: (@Sendable () -> Void)?
    private let onEnd: @Sendable (End) -> Void

    /// Nil when this path cannot carry it: a tunnel (the far end is this Mac itself), or the ports are not to be had.
    init?(tcp: Int32, plan: VideoPlan, ports: Ports = Ports(), allowLoopback: Bool = false, onPicture: @escaping @Sendable () -> Void, onEnd: @escaping @Sendable (End) -> Void) {
        self.onPicture = onPicture; self.onEnd = onEnd; fds = []; next = plan
        guard let a = Self.open(tcp, ports.sound, ports.farSound, allowLoopback) else { return nil }; fds = [a]
        guard let b = Self.open(tcp, ports.picture, ports.farPicture, allowLoopback) else { close(a); return nil }; fds = [a, b]
        Darwin.pipe(&pipe); for p in pipe { _ = fcntl(p, F_SETFL, O_NONBLOCK); _ = fcntl(p, F_SETFD, FD_CLOEXEC) }
    }
    func start() { let t = Thread { [self] in run() }; t.name = "remote video"; t.qualityOfService = .userInteractive; t.start() }

    /// The newest picture, once.
    public func take() -> VideoPicture? { lock.withLock { defer { newest = nil }; return newest } }
    /// Pictures shown under the present offer.
    public var pictures: Int { lock.withLock { shown } }
    public var everShown: Bool { lock.withLock { ever } }
    /// Pictures came for longer than a minute: what ended it is no fault of the way.
    public var lasted: Bool { lock.withLock { long } }
    private var long = false
    /// The Mac's display sleeps: nothing is due from it.
    func hold(_ h: Bool) { lock.withLock { held = h } }
    /// Something came on the main connection. Twice since the last of the video means that the network is there and only the video is not.
    func sign() { let now = Self.now(); lock.withLock { signed = now } }
    private var held = false, signed = 0.0
    var signGap = 1.0
    /// The screen has another size: new keys, new pictures. The old one stays until the first of them.
    func renew(_ p: VideoPlan) { lock.withLock { next = p; shown = 0 }; wake() }
    /// Behind another tab: nothing is decoded.
    public func rest(_ r: Bool) { lock.withLock { resting = r }; wake() }
    public func stop() { lock.withLock { stopped = true; newest = nil }; wake() }
    private func wake() { lock.withLock { if pipe[1] >= 0 { var b: UInt8 = 0; _ = write(pipe[1], &b, 1) } } }
    static func now() -> Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }

    /// The Mac sends to the address the session comes from, at its own two port numbers. Connected: nobody else's packets come in, and two
    /// sessions can have the same ports.
    private static func open(_ tcp: Int32, _ port: UInt16, _ far: UInt16, _ loopback: Bool) -> Int32? {
        var here = sockaddr_storage(), there = sockaddr_storage(), n = socklen_t(MemoryLayout<sockaddr_storage>.size), m = n
        func name(_ s: inout sockaddr_storage, _ f: (UnsafeMutablePointer<sockaddr>) -> Int32) -> Bool { withUnsafeMutablePointer(to: &s) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { f($0) == 0 } } }
        guard name(&here, { getsockname(tcp, $0, &n) }), name(&there, { getpeername(tcp, $0, &m) }), here.ss_family == there.ss_family else { return nil }
        guard loopback || !isLoopback(there) else { return nil }
        func put(_ a: inout sockaddr_storage, _ p: UInt16) { withUnsafeMutableBytes(of: &a) { $0.storeBytes(of: p.bigEndian, toByteOffset: 2, as: UInt16.self) } }
        put(&here, port); put(&there, far)
        let fd = socket(Int32(here.ss_family), SOCK_DGRAM, 0); guard fd >= 0 else { return nil }
        _ = fcntl(fd, F_SETFL, O_NONBLOCK); _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        for (k, v) in [(SO_REUSEADDR, 1), (SO_REUSEPORT, 1), (SO_RCVBUF, 4 << 20)] as [(Int32, Int32)] { var v = v; setsockopt(fd, SOL_SOCKET, k, &v, 4) }
        guard name(&here, { bind(fd, $0, n) }), name(&there, { connect(fd, $0, m) }) else { close(fd); return nil }
        return fd
    }
    static func isLoopback(_ a: sockaddr_storage) -> Bool {
        withUnsafeBytes(of: a) { b in a.ss_family == sa_family_t(AF_INET) ? b[4] == 127 : b[8..<23].allSatisfy { $0 == 0 } && b[23] == 1 || b[8..<18].allSatisfy { $0 == 0 } && b[18] == 255 && b[19] == 255 && b[20] == 127 }
    }

    // MARK: its thread

    private var sound: MediaFlow!, picture: MediaFlow!, plan: VideoPlan!, begun = 0.0, last = 0.0, hurt: Double?, needs: Double?, skipped: Int?, knocked = 0.0, seen = 0, strips: [CVPixelBuffer?] = []
    private let decoder = VideoDecoder()

    private func run() {
        var end: End?; let buf = UnsafeMutableRawBufferPointer.allocate(byteCount: 4096, alignment: 16); defer { buf.deallocate() }
        while end == nil {
            let (p, stop, rest) = lock.withLock { defer { next = nil }; return (next, stopped, resting) }
            if stop { break }
            if let p { do { try begin(p) } catch { end = .blocked; break } }
            var units: [VideoUnit] = []
            for (fd, flow) in zip(fds, [sound!, picture!]) {
                // As many as came while the last picture was decoded, but time must go on for the other socket.
                for _ in 0..<2048 { let n = recv(fd, buf.baseAddress!, buf.count, 0); if n <= 0 { break }; units += flow.receive(UnsafeMutableRawBufferPointer(rebasing: buf[..<n]), now: Self.now()) }
                let t = flow.tick(now: Self.now()); units += t.units; for d in t.send { _ = send(fd, d, d.count, 0) }
            }
            if rest { if let u = units.last { skipped = u.number }; strips = []; last = Self.now(); hurt = nil; openedAtLast = picture.content }
            else {
                // Back on screen: what was not decoded is missing, so a whole picture is asked for, once.
                if let k = skipped { skipped = nil; picture.decoderFailed(units.last?.number ?? k, now: Self.now()) } else { for u in units { decode(u) } }
            }
            end = judge(Self.now()); if end != nil { break }
            var p3 = [pollfd(fd: fds[0], events: Int16(POLLIN), revents: 0), pollfd(fd: fds[1], events: Int16(POLLIN), revents: 0), pollfd(fd: pipe[0], events: Int16(POLLIN), revents: 0)]
            poll(&p3, 3, Int32(max(1, min(sound.pause, picture.pause) * 1000)))
            if p3[2].revents != 0 { while read(pipe[0], buf.baseAddress!, 64) > 0 {} }
        }
        for f in fds { close(f) }; decoder.drop()
        let told = lock.withLock { defer { for p in pipe { close(p) }; pipe = [-1, -1] }; return stopped }
        if let end, !told { onEnd(end) }
        let last = Unmanaged.passRetained(Held(onPicture)); onPicture = nil; onFirst = nil; DispatchQueue.main.async { last.release() }
    }

    private func begin(_ p: VideoPlan) throws {
        // Our own reports are numbered on: a number is never used twice with one key.
        sound = try .sound(p.offer, reports: sound?.reports ?? 0); picture = try .picture(p.offer, reports: picture?.reports ?? 0)
        plan = p; begun = Self.now(); last = begun; knocked = 0; hurt = nil; needs = nil; unseen = nil; grace = begun; skipped = nil; strips = []; seen = 0; openedAtLast = 0; lock.withLock { shown = 0 }
    }

    private func judge(_ now: Double) -> End? {
        let heard = max(sound.lastHeard ?? 0, picture.lastHeard ?? 0)
        if heard == 0, now - knocked >= 0.5 {
            // An empty report opens a firewall between us for what comes back.
            knocked = now; for (fd, f) in zip(fds, [sound!, picture!]) { if let d = f.knock() { _ = send(fd, d, d.count, 0) } }
        }
        let (asleep, sign) = lock.withLock { (held, signed) }
        if asleep { begun = now; last = now; hurt = nil; needs = nil; unseen = nil; grace = now; openedAtLast = picture.content; return nil }
        guard seen > 0 else {
            if let hurt, now - hurt >= 5 { return .unreadable }
            return now - begun < (heard == 0 ? deaf : firstWait) || resting(now) ? nil : picture.statistics.pictures > 0 ? .unreadable : everShown ? .stopped : heard == 0 || picture.content == 0 ? .blocked : .stopped
        }
        // Is it the video that is silent, or the network? With the network gone the last picture stays, and it all goes on by itself.
        let quiet = now - max(heard, grace)
        if max(heard, grace) != since { since = max(heard, grace); signs = [] }
        if signs.count != 2, sign > (signs.last.map { $0 + signGap } ?? since) { signs.append(sign) }
        if quiet >= silence {
            if signs.count == 2 ? now - signs[1] >= signGap * 2 : sign == 0 && heard - started >= 6 || quiet >= gone { return .stopped }
            // Its return finds every other wait at its beginning.
            back = now; needs = nil; hurt = nil; last = now; openedAtLast = picture.content; unseen = nil; return nil
        }
        // Counted while the Mac is heard: a still screen has no pictures to count by.
        if let firstEver, now - firstEver >= enough { lock.withLock { long = true } }
        if let hurt, now - hurt >= 5 { return .unreadable }
        // The picture's own flow reports every second, whatever the screen does.
        if now - max(picture.lastHeard ?? 0, grace, back) >= broken { return .stopped }
        if !picture.needsKey || skipped != nil { needs = nil } else if needs == nil { needs = now }
        if let needs, now - needs >= broken { return .stopped }
        // From the moment they came, not from the last picture: after a still screen that is long ago, and one large picture is many packets.
        if !waiting { unseen = nil } else if unseen == nil { unseen = now }
        if let unseen, now - unseen >= broken { return .stopped }
        return nil
    }
    private var unseen: Double?, grace = 0.0, back = 0.0, firstEver: Double?, started = 0.0, since = 0.0, signs: [Double] = []
    /// Behind another tab nothing is shown, and that is no fault: the wait starts anew.
    private func resting(_ now: Double) -> Bool { guard skipped != nil else { return false }; begun = now; return true }
    /// Pictures come and none could be shown.
    private var waiting: Bool { picture.content - openedAtLast > 200 }
    private var openedAtLast = 0

    private func decode(_ u: VideoUnit) {
        if u.strip == 0 { strips = [] }
        guard let b = decoder.decode(u) else {
            strips = []; picture.decoderFailed(u.number, now: Self.now()); if hurt == nil { hurt = Self.now() }; return
        }
        hurt = nil; guard strips.count == u.strip else { return }
        strips.append(b); guard u.last else { return }
        let all = strips.compactMap { $0 }, w = min(plan.width, all.map { CVPixelBufferGetWidth($0) }.min()!), h = min(plan.height, all.reduce(0) { $0 + CVPixelBufferGetHeight($1) }); strips = []
        last = Self.now(); if seen == 0 { started = last }; seen += 1; openedAtLast = picture.content
        let new = firstEver == nil; if new { firstEver = last }
        lock.withLock { if !stopped, next == nil { newest = VideoPicture(strips: all, width: w, height: h); shown = seen; ever = true } }
        onPicture?(); if new { onFirst?() }
    }
}

/// HEVC pictures to surfaces on the graphics chip. One decoder for all strips: they are one stream.
final class VideoDecoder {
    private var format: CMVideoFormatDescription?, session: VTDecompressionSession?, sets: [[UInt8]] = []

    func drop() { if let session { VTDecompressionSessionInvalidate(session) }; session = nil; format = nil; sets = [] }
    func decode(_ u: VideoUnit) -> CVPixelBuffer? {
        if !u.sets.isEmpty, u.sets != sets { guard open(u.sets) else { drop(); return nil } }
        guard let session, let format, let sample = Self.sample(u.data, format) else { return nil }
        final class Box: @unchecked Sendable { var b: CVPixelBuffer?, s = noErr }
        let out = Box()
        // In step: a picture is there when the call comes back, a few thousandths of a second later.
        let s = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in out.s = status; if status == noErr { out.b = image } }
        if s == noErr { VTDecompressionSessionWaitForAsynchronousFrames(session) }
        // The decoder itself is gone, not only this picture: the next whole one gets a new one.
        for e in [s, out.s] where Self.fatal(e) { drop(); return nil }
        guard s == noErr else { return nil }
        return out.b
    }
    static func fatal(_ s: OSStatus) -> Bool { [kVTInvalidSessionErr, kVTVideoDecoderMalfunctionErr, kVTVideoDecoderRemovedErr, kVTSessionMalfunctionErr].contains(s) }
    private func open(_ new: [[UInt8]]) -> Bool {
        var f: CMFormatDescription?
        let made = Self.pointers(new) { p, n in CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: new.count, parameterSetPointers: p, parameterSetSizes: n, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &f) }
        guard made == noErr, let f else { return false }
        let d = CMVideoFormatDescriptionGetDimensions(f); guard d.width > 0, d.height > 0, Int(d.width) * Int(d.height) <= 7680 * 4320 else { return false }
        if let session, VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: f) { format = f; sets = new; return true }
        if let session { VTDecompressionSessionInvalidate(session) }; session = nil
        var s: VTDecompressionSession?
        let want = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_444YpCbCr8BiPlanarFullRange, kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary, kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        guard VTDecompressionSessionCreate(allocator: nil, formatDescription: f, decoderSpecification: nil, imageBufferAttributes: want, decompressionSessionOut: &s) == noErr, let s else { return false }
        VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue); session = s; format = f; sets = new; return true
    }
    private static func pointers<T>(_ a: [[UInt8]], _ f: (UnsafePointer<UnsafePointer<UInt8>>, UnsafePointer<Int>) -> T) -> T {
        let copies = a.map { b in let p = UnsafeMutablePointer<UInt8>.allocate(capacity: b.count); p.initialize(from: b, count: b.count); return p }; defer { copies.forEach { $0.deallocate() } }
        return f(copies.map { UnsafePointer($0) }, a.map(\.count))
    }
    private static func sample(_ d: [UInt8], _ f: CMFormatDescription) -> CMSampleBuffer? {
        var b: CMBlockBuffer?, s: CMSampleBuffer?, n = d.count
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: n, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: n, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &b) == noErr, let b,
              CMBlockBufferReplaceDataBytes(with: d, blockBuffer: b, offsetIntoDestination: 0, dataLength: n) == noErr,
              CMSampleBufferCreateReady(allocator: nil, dataBuffer: b, formatDescription: f, sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &n, sampleBufferOut: &s) == noErr else { return nil }
        return s
    }
}
