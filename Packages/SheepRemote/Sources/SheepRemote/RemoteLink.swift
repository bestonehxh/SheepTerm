import Foundation
@_exported import SheepRemoteCore

/// One remote desktop connection: a socket, a self-pipe and one thread, the way SSHWorker drives SheepSSH. The engine
/// runs on that thread alone; the outside talks through `run` / `type` and hears through `onEvent` (link thread).
public final class RemoteLink: @unchecked Sendable {
    public enum Event: Sendable {
        /// The server's certificate (lowercase hex SHA-256). Nothing secret has been sent; answer with `trust()` or `stop()`.
        case certificate(String)
        case login(LoginNeed)
        /// The login is done and the desktop is on its way.
        case ready
        /// There is something to see: a first picture that is not all black, or a black one that stays so.
        case shown
        case picture
        /// The far end wants another pointer shown (`engine.pointerShape`).
        case pointer
        case clipboard(String)
        /// Something was copied over there, text or not.
        case copied
        /// Last event. `refused` = the login was turned down.
        case ended(String, refused: Bool)
    }
    public let engine: RemoteEngine
    public var onEvent: (@Sendable (Event) -> Void)?
    /// Watches the network under the connected socket: given its descriptor and one to write a byte to. `lost` = why the
    /// connection cannot go on (the Mac is on another network), which the socket itself does not say for minutes.
    public struct Watch: Sendable {
        let lost: @Sendable () -> String?, stop: @Sendable () -> Void
        public init(lost: @escaping @Sendable () -> String?, stop: @escaping @Sendable () -> Void) { self.lost = lost; self.stop = stop }
    }
    public var onSocket: (@Sendable (_ fd: Int32, _ wake: Int32) -> Watch)?
    private let host: String, port: Int
    private var fd: Int32 = -1, pipe: [Int32] = [-1, -1], tls: MemoryTLS?, pending: [UInt8] = [], sent = 0
    private let qlock = NSLock()
    private var queue: [(RemoteEngine) -> Void] = [], stopped = false
    /// Typed input in order; a Unicode unit holds the ones after it back for the engine's `textPace`.
    private var typed: [(text: Bool, run: (RemoteEngine) -> Void)] = [], typedAt = 0, notBefore = 0.0, holdUntil = 0.0
    /// A server that takes the connection and then says nothing; the time a person needs for a question does not count.
    var patience = 30_000.0
    /// What may wait for a server that does not read.
    var maxQueued = 64 << 20
    private var heard = 0.0
    /// Files being pasted are read here: a slow disk must not hold up the picture.
    private let reader = DispatchQueue(label: "remote files", qos: .userInitiated, attributes: .concurrent)
    /// The last piece asked for. A dead network disk never answers: then the far end is told so, and the next paste works.
    private var reading: FileRead?, readUntil = 0.0; var readPatience = 60_000.0
    /// Keys and clicks made after a paste wait until it is known what is pasted.
    private var preparing = 0, prepared = 0, prepareUntil = 0.0, offerWaited = false; var preparePatience = 10_000.0
    /// In the order of `type`: `work` on a queue of its own, then `then` with what came of it, or nil if it took too long.
    public func type<T: Sendable>(after work: @escaping @Sendable () -> T?, _ then: @escaping @Sendable (RemoteEngine, T?) -> Void) {
        type { [weak self] _ in guard let self else { return }
            preparing += 1; let me = preparing; prepareUntil = Self.now() + preparePatience; giveUp = { then($0, nil) }
            reader.async { let r = work(); self.run { [weak self] e in guard let self, me == preparing, prepared < me else { return }; done(e) { then($0, r) } } }
        }
    }
    private var giveUp: ((RemoteEngine) -> Void)?
    private func done(_ e: RemoteEngine, _ f: (RemoteEngine) -> Void) { prepared = preparing; giveUp = nil; f(e); holdUntil = Self.now() + 1000 }
    private var toldReady = false, toldLogin = false, toldCertificate = false
    /// All black since then, in that many updates.
    private var toldShown = false, readySince: Double?, blackSince: Double?, seen = 0
    /// Windows is black for a while after a login; a sleeping screen is black for good. Longer without any picture.
    var blackPatience = 8000.0, emptyPatience = 30_000.0

    public init(host: String, port: Int, engine: RemoteEngine) { self.host = host; self.port = port; self.engine = engine }

    public func start() {
        Darwin.pipe(&pipe); for p in pipe { _ = fcntl(p, F_SETFL, O_NONBLOCK); _ = fcntl(p, F_SETFD, FD_CLOEXEC) }
        engine.onClipboard = { [weak self] s in self?.onEvent?(.clipboard(s)) }
        engine.shouldStop = { [weak self] in self?.isStopped ?? true }
        engine.onCopied = { [weak self] in self?.onEvent?(.copied) }
        if let c = engine as? RDPClient {
            c.onRead = { [weak self, reader] r in
                self?.reading = r; self?.readUntil = Self.now() + (self?.readPatience ?? 0)
                reader.async { let b = r.load(); self?.run { ($0 as? RDPClient)?.answer(r, b) } }
            }
        }
        let t = Thread { [self] in
            do { try connect(); try loop() } catch {
                // It hung up on the offer: the next connection has to do without one.
                if let v = video, videoEnd == nil, (engine as? RFBClient)?.videoOffered == true, !v.everShown { qlock.withLock { ended = .blocked; cutOff = true } }
                let e = error as? RemoteError
                if !isStopped { onEvent?(.ended(e?.description ?? "\(error)", refused: e?.refused ?? false)) }
            }
            video?.stop(); if fd >= 0 { close(fd) }
            qlock.lock(); if flow?.everShown == true { worked = true }; flow = nil; stopped = true; for p in pipe { close(p) }; pipe = [-1, -1]; queue = []; qlock.unlock()
            engine.stopHolding(); engine.shouldStop = nil          // a paste still held keeps the engine alive
            engine.onClipboard = nil; engine.onCopied = nil; (engine as? RDPClient)?.onRead = nil; giveUp = nil; reading = nil
            // It holds the view: closed while still dialling, this would be its last reference, and a view must go on main.
            let last = Unmanaged.passRetained(Held(onEvent)); onEvent = nil
            DispatchQueue.main.async { last.release() }
        }
        t.qualityOfService = .userInteractive; t.name = "remote desktop"; t.start()
    }
    private var gave = false
    /// The password is on its way; may be asked at any time, unlike the engine.
    public var gaveLogin: Bool { qlock.lock(); defer { qlock.unlock() }; return gave }
    /// Ends it; no event follows.
    public func stop() { qlock.lock(); stopped = true; wake(); qlock.unlock() }
    private var isStopped: Bool { qlock.lock(); defer { qlock.unlock() }; return stopped }
    private func wake() { if pipe[1] >= 0 { var b: UInt8 = 0; write(pipe[1], &b, 1) } }

    public func run(_ f: @escaping @Sendable (RemoteEngine) -> Void) { qlock.lock(); if !stopped { queue.append(f); wake() }; qlock.unlock() }
    /// Keys, clicks and text, kept in the order they were made.
    public func type(text: Bool = false, _ f: @escaping @Sendable (RemoteEngine) -> Void) { run { [weak self] _ in self?.typed.append((text, f)) } }
    public func trust() { run { [weak self] e in self?.trusted = true; self?.tls?.trust(); e.trust() } }
    private var trusted = false, toldPointers = 0
    /// High Performance, while it runs or is being started.
    public var video: VideoFlow? { qlock.withLock { flow } }
    private var flow: VideoFlow?, toldVideo = 0, aliveAt = 0.0, videoOver: VideoFlow.End?
    /// The video was tried and is gone; the next connection has to do without, or with `unreadable` in another form.
    public var videoEnd: VideoFlow.End? { qlock.withLock { ended } }
    private var ended: VideoFlow.End?
    /// It has shown pictures, however the connection ended.
    public var videoWorked: Bool { qlock.withLock { worked || flow?.everShown == true } }
    private var worked = false
    /// It ran for more than a minute.
    public var videoLasted: Bool { qlock.withLock { lasted } }
    /// The Mac itself said no, somebody else may have its video: that says nothing about the way there.
    public var videoRefused: Bool { qlock.withLock { refusedVideo } }
    /// The connection was lost on the offer, before a picture: the next one does without, but it says nothing about the way there.
    public var videoCutOff: Bool { qlock.withLock { cutOff } }
    private var lasted = false, refusedVideo = false, cutOff = false
    var videoPorts = VideoFlow.Ports(), videoOnLoopback = false, videoSetUp: ((VideoFlow) -> Void)?
    /// One turn of the video's side of the session, on the link's thread.
    private func film() throws {
        guard let c = engine as? RFBClient else { return }
        c.videoTurn(); video?.hold(c.videoSleeps)
        if let p = c.videoPlan, p.number != toldVideo {
            toldVideo = p.number; aliveAt = Self.now()
            if let v = video { v.renew(p); c.offerVideo() }
            else if let tell = onEvent, let v = VideoFlow(tcp: fd, plan: p, ports: videoPorts, allowLoopback: videoOnLoopback, onPicture: { tell(.picture) }, onEnd: { [weak self] e in guard let self else { return }; run { [weak self] _ in self?.videoOver = e } }) {
                qlock.withLock { flow = v }; v.rest(c.paused); v.onFirst = { [weak self] in self?.run { _ in } }; videoSetUp?(v); v.start(); c.offerVideo()
            } else { c.noVideo() }
            try flush()
        }
        guard c.videoOffered, let v = video else { return }
        if c.videoRefused != nil, v.pictures == 0 { videoOver = v.everShown ? .stopped : .blocked; qlock.withLock { refusedVideo = true } }
        if let videoOver { let w = v.everShown, l = v.lasted; qlock.withLock { ended = videoOver; worked = w; lasted = l }; throw RemoteError("High Performance stopped") }
        if Self.now() - aliveAt >= 20_000 { aliveAt = Self.now(); c.stayAlive(); try flush() }
    }
    /// Both on the link's thread: a video that is just being started would miss a word said beside it.
    public func pause(_ p: Bool) { run { [weak self] in $0.setPaused(p); self?.video?.rest(p) } }
    public func login(user: String, password: String) { run { [weak self] e in self?.toldLogin = false; e.login(user: user, password: password) } }

    private final class Held { let f: (@Sendable (Event) -> Void)?; init(_ f: (@Sendable (Event) -> Void)?) { self.f = f } }
    private static func now() -> Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e6 }

    /// Every address of the name, 15 s in all, given up at once when stopped.
    private func connect() throws {
        var hints = addrinfo(), list: UnsafeMutablePointer<addrinfo>?; hints.ai_socktype = SOCK_STREAM; hints.ai_flags = AI_ADDRCONFIG
        let rc = getaddrinfo(host, String(port), &hints, &list)
        guard rc == 0, let list else { throw RemoteError("cannot find \(host)") }
        defer { freeaddrinfo(list) }
        let deadline = Self.now() + 15000; var why = "no answer from \(host):\(port)", next: UnsafeMutablePointer<addrinfo>? = list
        while let a = next, !isStopped {
            next = a.pointee.ai_next
            let s = socket(a.pointee.ai_family, SOCK_STREAM, 0); guard s >= 0 else { continue }
            _ = fcntl(s, F_SETFL, O_NONBLOCK); _ = fcntl(s, F_SETFD, FD_CLOEXEC)
            for (level, name, v) in [(IPPROTO_TCP, TCP_NODELAY, 1), (SOL_SOCKET, SO_NOSIGPIPE, 1), (SOL_SOCKET, SO_KEEPALIVE, 1), (IPPROTO_TCP, TCP_NOTSENT_LOWAT, 1 << 16), (IPPROTO_TCP, TCP_KEEPALIVE, 30), (IPPROTO_TCP, TCP_KEEPINTVL, 10), (IPPROTO_TCP, TCP_KEEPCNT, 4), (IPPROTO_TCP, TCP_RXT_CONNDROPTIME, 60)] as [(Int32, Int32, Int32)] { var v = v; setsockopt(s, level, name, &v, 4) }
            var err: Int32 = 0
            if Darwin.connect(s, a.pointee.ai_addr, a.pointee.ai_addrlen) != 0 {
                err = errno
                if err == EINPROGRESS {
                    err = ETIMEDOUT; let until = next == nil ? deadline : min(deadline, Self.now() + 5000)
                    var p = pollfd(fd: s, events: Int16(POLLOUT), revents: 0)
                    while Self.now() < until, !isStopped { if poll(&p, 1, 100) > 0 { var n = socklen_t(4); getsockopt(s, SOL_SOCKET, SO_ERROR, &err, &n); break } }
                }
            }
            if err == 0 { fd = s; return }
            close(s); if err == ECONNREFUSED { why = "\(host):\(port) refused the connection" } else if err != ETIMEDOUT { why = String(cString: strerror(err)) }
        }
        throw RemoteError(why)
    }

    private func loop() throws {
        let cap = 1 << 20, buf = UnsafeMutablePointer<UInt8>.allocate(capacity: cap), plain = UnsafeMutablePointer<UInt8>.allocate(capacity: 1 << 18)
        defer { buf.deallocate(); plain.deallocate() }
        heard = Self.now()
        let watch = onSocket?(fd, pipe[1]); defer { watch?.stop() }
        while !isStopped {
            if let why = watch?.lost() { throw RemoteError(why) }
            try flush(); tell(); try film()
            let asking = engine.ready || engine.wantsLogin != nil || tls?.waiting == true || engine.waitsForPerson || !trusted && engine.fingerprint != nil
            if asking { heard = Self.now() } else if Self.now() - heard >= patience { throw gone("no answer from \(host):\(port)") }
            var fds = [pollfd(fd: fd, events: Int16(POLLIN) | (sent < pending.count || engine.hasMore ? Int16(POLLOUT) : 0), revents: 0), pollfd(fd: pipe[0], events: Int16(POLLIN), revents: 0)]
            // The wait for the far end's word on an offer begins when the offer has left.
            let waits = engine.holdsTyping && engine.offerWaits; if waits || offerWaited { holdUntil = Self.now() + 1000 }; offerWaited = waits
            let due = prepared < preparing ? prepareUntil : waits ? .infinity : engine.holdsTyping ? holdUntil : typedAt < typed.count ? notBefore : asking ? .infinity : heard + patience
            let black = toldShown || !engine.ready ? .infinity : (blackSince.map { $0 + blackPatience } ?? readySince.map { $0 + emptyPatience } ?? .infinity)
            let soon = min(due, black, reading == nil ? .infinity : readUntil), wait: Int32 = soon == .infinity ? (toldVideo > 0 ? 1000 : -1) : Int32(max(0, min(1000, (soon - Self.now()).rounded(.up))))
            poll(&fds, 2, wait)
            if asking { heard = Self.now() }                 // the time a person took to answer is not the server's silence
            if fds[1].revents != 0 {
                while read(pipe[0], buf, 64) > 0 {}
                qlock.lock(); let q = queue; queue = []; qlock.unlock()
                for f in q { f(engine) }
                if let e = engine.failure { throw e }
                if let tls, !tls.up { try tls.handshake(); if tls.up { up(tls); try pump(tls, plain) } }
            }
            if let r = reading, Self.now() >= readUntil { reading = nil; (engine as? RDPClient)?.answer(r, nil) }
            try typeAhead()
            if fds[0].revents != 0, fds[0].revents & Int16(POLLOUT) == 0 || fds[0].revents & Int16(POLLIN) != 0 {
                let n = read(fd, buf, cap)
                if n > 0 { if (engine as? RFBClient)?.mustEncrypt != true { heard = Self.now() }; video?.sign(); try receive(UnsafeBufferPointer(start: buf, count: n), plain) }
                else if n == 0 { throw gone("the server closed the connection") }
                else if errno != EAGAIN && errno != EINTR { throw gone("connection lost (\(String(cString: strerror(errno))))") }
            }
        }
    }
    /// Some servers say no and close without the reason that should follow.
    private func gone(_ why: String) -> RemoteError { engine.loginRefused ? RemoteError("wrong password", refused: true) : RemoteError(why) }
    private func typeAhead() throws {
        if prepared < preparing { guard Self.now() >= prepareUntil, let giveUp else { return }; done(engine, giveUp) }
        if engine.holdsTyping, !engine.offerWaits, Self.now() >= holdUntil { engine.stopHolding() }
        while typedAt < typed.count, Self.now() >= notBefore, !engine.holdsTyping, prepared == preparing {
            let t = typed[typedAt]; typedAt += 1; t.run(engine); if engine.holdsTyping { holdUntil = Self.now() + 1000 }
            if t.text, engine.textPace > 0 { notBefore = Self.now() + Double(engine.textPace); try flush() }
        }
        if typedAt == typed.count { typed.removeAll(keepingCapacity: true); typedAt = 0 }
    }
    private func receive(_ b: UnsafeBufferPointer<UInt8>, _ plain: UnsafeMutablePointer<UInt8>) throws {
        guard let tls else {
            try engine.feed(b)
            if let c = engine as? RDPClient, c.wantsTLS { try flush(); tls = MemoryTLS(); try tls!.handshake() }
            return
        }
        try tls.receive(b)
        if !tls.up { try tls.handshake(); if tls.up { up(tls) } else { return } }
        try pump(tls, plain)
    }
    private func up(_ tls: MemoryTLS) { (engine as? RDPClient)?.tlsReady(publicKey: tls.publicKey) }
    private func pump(_ tls: MemoryTLS, _ plain: UnsafeMutablePointer<UInt8>) throws {
        while true { let n = try tls.read(plain, 1 << 18); if n == 0 { return }; try engine.feed(UnsafeBufferPointer(start: plain, count: n)); if isStopped { return } }
    }
    private func tell() {
        if let tls, tls.waiting, !toldCertificate { toldCertificate = true; onEvent?(.certificate(tls.fingerprint)) }
        if let f = engine.fingerprint, !toldCertificate { toldCertificate = true; onEvent?(.certificate(f)) }
        if let need = engine.wantsLogin, !toldLogin { toldLogin = true; onEvent?(.login(need)) }
        if engine.ready, !toldReady { toldReady = true; onEvent?(.ready) }
        engine.lock.lock(); let d = !engine.dirty.isEmpty; engine.lock.unlock()
        if d { onEvent?(.picture) }
        if engine.pointerShapes != toldPointers { toldPointers = engine.pointerShapes; onEvent?(.pointer) }
        guard engine.ready, !toldShown else { return }
        if readySince == nil { readySince = Self.now() }
        if engine.updates != seen { seen = engine.updates; if !engine.fb.isBlack { toldShown = true } }
        if video?.everShown == true { toldShown = true }           // its rectangles may be black, and no more of them come
        if engine.updates > 0, blackSince == nil { blackSince = Self.now() }
        if !toldShown, Self.now() >= (blackSince.map { $0 + blackPatience } ?? readySince! + emptyPatience) { toldShown = true }
        if toldShown { onEvent?(.shown) }
    }
    private func flush() throws {
        var topped = false                                        // one portion a turn: what came or was typed meanwhile goes next
        while true {
            if engine.hasMore, sent == pending.count, !topped { topped = true; engine.topUp() }
            let o = engine.takeOutput(); if o.isEmpty { break }
            if let tls, tls.up { tls.write(o) } else { pending += o }
        }
        if let tls { pending += tls.takeOutput() }
        while sent < pending.count {
            if engine.loginSent, !gave { qlock.lock(); gave = true; qlock.unlock() }
            let n = pending.withUnsafeBytes { write(fd, $0.baseAddress! + sent, pending.count - sent) }
            if n > 0 { sent += n } else if errno == EAGAIN {
                if pending.count - sent > maxQueued { throw RemoteError("the server stopped reading") }
                if sent > 1 << 20 { pending.removeFirst(sent); sent = 0 }
                return
            } else if errno != EINTR { throw gone("connection lost (\(String(cString: strerror(errno))))") }
        }
        pending.removeAll(keepingCapacity: true); sent = 0
    }
}
