import Foundation

/// RFB 3.8 client, sans I/O like SheepSSH: bytes in through `feed`, bytes out through `takeOutput`.
/// Not thread-safe; the owner calls it on one queue and takes `lock` around the picture.
public final class RFBClient: RemoteEngine {
    public enum Encoding: Int32 { case raw = 0, copyRect = 1, zrle = 16 }
    public private(set) var fb = Framebuffer(width: 1, height: 1)
    /// Changes of finished updates only: a half-decoded update is never painted.
    public private(set) var dirty = Dirty()
    private var partial = Dirty()
    public let lock = NSLock()
    public private(set) var name = "", ready = false, extendedKeys = false
    public private(set) var updates = 0, rects = 0, bytes = 0
    public var onClipboard: ((String) -> Void)?, onCopied: (() -> Void)?
    public var shouldStop: (() -> Bool)?
    public private(set) var wantsLogin: LoginNeed?
    /// The Mac login (type 30) was used: whoever answers it can read the name and the password, where the VNC password
    /// (type 2) shows only a hash of eight characters. The owner remembers this per server; `trustsMacLogin` = false
    /// asks before a SAVED login goes that way.
    public private(set) var usedMacLogin = false
    private let trustsMacLogin: Bool
    public let textPace = 0
    public private(set) var farEnd = KeyPlan.Target.pc
    /// Hidden tab: no request outstanding = the server sends nothing.
    public private(set) var paused = false

    private enum State { case version, security, legacySecurity, vncChallenge, appleLogin, srp, login, sessionQuestion, sessionAnswer, result, reason, serverInit, message, rect(Int), skip(Int) }
    private var state = State.version
    private var buf = [UInt8](), at = 0
    private var out = [UInt8]()
    private let zrle = ZRLEDecoder()
    private let encodings: [Encoding]
    private var requested = false
    /// RFB minor version in use: 3, 7 or 8.
    private var minor = 8
    /// 3.889: the Mac's order of the mouse buttons.
    private var speaksMac = false
    /// False = a Mac is spoken to as any VNC server is (3.8, logins 30 and 2): for an app that cannot ask about its key (`fingerprint`).
    private let macSession: Bool
    /// The Mac's own login (33): it proves who it is, and the session is encrypted with a key both now have. From there on
    /// its pictures come by themselves and carry its pointer; nothing is ever sent or shown unencrypted.
    private var srp: AppleSRP?, macKey: [UInt8]?, sealer: AppleRecords.Sealer?, opener: AppleRecords.Opener?, rest: [UInt8]?
    /// This server has logged in that way before. One that no longer does is asked about like a changed key: `noProof`.
    private let provesItself: Bool
    public static let noProof = String(repeating: "0", count: 64)
    private var unproven: (() -> Void)?
    /// Tests alone: the real numbers take the other half a second of plain arithmetic.
    var group = SRPMath.Group.apple
    /// What went wrong in `trust` or `login`, which cannot throw.
    public private(set) var failure: Error?
    /// The RSA key of the Mac (SHA-256, lowercase hex): the owner compares it and calls `trust`.
    public private(set) var fingerprint: String?
    /// The person at the Mac is being asked whether we may look on.
    public private(set) var waitsForPerson = false
    private let zlib = Inflate()
    private var armed: Apple.Layout?, armedAgain = 0, armedAt = -1e9
    var clock: () -> Double = { ProcessInfo.processInfo.systemUptime }
    public private(set) var pointerShape: PointerShape?, pointerShapes = 0
    private var shapes: [Int: PointerShape] = [:], shapeOrder: [Int] = []
    private var pendingLogin: ((String, String) -> Void)?
    private var user = "", password: String?
    public private(set) var loginSent = false, loginRefused = false
    public init(user: String = "", password: String? = nil, trustsMacLogin: Bool = true, provesItself: Bool = false, videoStrips: Int = 0, macSession: Bool = true, encodings: [Encoding] = [.copyRect, .zrle, .raw]) {
        self.macSession = macSession
        self.videoStrips = videoStrips; self.provesItself = provesItself; self.trustsMacLogin = trustsMacLogin; self.user = user; self.password = password; self.encodings = encodings
    }

    public func takeOutput() -> [UInt8] { defer { out.removeAll(keepingCapacity: true) }; return out }
    public func takeDirty() -> Dirty { defer { dirty.clear() }; return dirty }

    private var left: Int { buf.count - at }
    private func u8(_ o: Int) -> Int { Int(buf[at + o]) }
    private func u16(_ o: Int) -> Int { u8(o) << 8 | u8(o + 1) }
    private func u32(_ o: Int) -> Int { u16(o) << 16 | u16(o + 2) }
    private func put16(_ v: Int) { out += [UInt8(v >> 8 & 255), UInt8(v & 255)] }
    private func put32(_ v: Int) { put16(v >> 16 & 0xFFFF); put16(v & 0xFFFF) }

    public func feed(_ data: UnsafeBufferPointer<UInt8>) throws {
        bytes += data.count
        if opener == nil {
            try take(data)
            // The keys came in the middle of what was read: the rest is encrypted.
            guard let r = rest else { return }; rest = nil
            try r.withUnsafeBufferPointer { try open($0) }
        } else { try open(data) }
    }
    private func open(_ data: UnsafeBufferPointer<UInt8>) throws { try opener!.open(data) { b in try b.withUnsafeBufferPointer { try take($0) } } }
    private func take(_ data: UnsafeBufferPointer<UInt8>) throws {
        if at > 0 { buf.removeFirst(at); at = 0 }
        buf.append(contentsOf: data)
        while shouldStop?() != true, try step() {}
    }
    /// One message of ours; a Mac's session puts each into a record of its own.
    private func post(_ make: () -> Void) {
        let from = out.count; make()
        guard let sealer, out.count > from else { return }
        // It fails only where the system has no AES: then nothing goes rather than something unencrypted.
        let m = Array(out[from...]); out.removeLast(out.count - from); out += (try? sealer.seal(m)) ?? []
    }
    private func post(_ m: [UInt8]) { post { out += m } }

    private func step() throws -> Bool {
        switch state {
        case .version:
            guard left >= 12 else { return false }
            guard buf[at..<at + 4].elementsEqual("RFB ".utf8) else { throw RFBError("not a VNC server") }
            // macOS says 003.889; anything unknown is spoken to as the version below it, as the protocol asks.
            let said = Int(String(decoding: buf[(at + 8)..<(at + 11)], as: UTF8.self)) ?? 3
            let major = Int(String(decoding: buf[(at + 4)..<(at + 7)], as: UTF8.self)) ?? 3
            if said == 889 { farEnd = .mac }                      // only Apple's server says 889
            minor = said >= 8 || major > 3 ? 8 : said == 7 ? 7 : 3
            speaksMac = macSession && said == 889
            at += 12; out += Array((speaksMac ? "RFB 003.889\n" : "RFB 003.00\(minor)\n").utf8); state = minor == 3 ? .legacySecurity : .security
        case .security:
            guard left >= 1, left >= 1 + max(u8(0), 0) else { return false }
            let n = u8(0); if n == 0 { at += 1; state = .reason; return true }
            let offered = Array(buf[(at + 1)..<(at + 1 + n)]); at += 1 + n
            // Not over a VNC password that was given for a Mac without an account.
            if speaksMac, offered.contains(33), provesItself || !(user.isEmpty && password != nil && offered.contains(2)) { return beginProof() }
            guard let t = RFBClient.choose(offered, hasUser: !user.isEmpty) else { throw RFBError("this VNC server only offers security we do not support (\(offered.map(String.init).joined(separator: ", ")))") }
            return known { [unowned self] in out.append(UInt8(t)); begin(t) }
        case .legacySecurity:
            guard left >= 4 else { return false }
            let t = u32(0); at += 4
            if t == 0 { state = .reason } else if t == 1 || t == 2 { return known { [unowned self] in begin(t) } } else { throw RFBError("this VNC server only offers security we do not support (\(t))") }
        case .vncChallenge:
            guard left >= 16 else { return false }
            let c = Array(buf[at..<(at + 16)]); at += 16
            ask(.password) { [unowned self] _, pw in out += VNCAuth.response(password: pw, challenge: c); state = .result }
            return false
        case .appleLogin:
            guard left >= 4 else { return false }
            let n = u16(2); guard (128...512).contains(n) else { throw RFBError("login key size") }
            guard left >= 4 + n * 2 else { return false }
            let g = Array(buf[at..<(at + 2)]), p = Array(buf[(at + 4)..<(at + 4 + n)]), y = Array(buf[(at + 4 + n)..<(at + 4 + n * 2)]); at += 4 + n * 2
            let dh = try AppleDH(generator: g, prime: p, server: y)
            ask(.userAndPassword) { [unowned self] u, pw in out += dh.reply(user: u, password: pw).bytes; state = .result }
            return false
        case .srp:
            guard let srp, left > 0 else { return false }
            let b = Array(buf[at...]); at = buf.count; try srp.feed(b); out += srp.takeOutput()
            if srp.waitsForOwner, fingerprint == nil { fingerprint = sha256(srp.serverKey!).map { String(format: "%02x", $0) }.joined() }
            guard let k = srp.loginKey else { return false }
            buf = srp.rest; at = 0; macKey = k; self.srp = nil; password = nil; out.append(0xC1); state = .serverInit
        case .sessionQuestion:
            // Another person's session is on the screen: look on with them.
            guard left >= 2 else { return false }; let n = u16(0); guard (10...4096).contains(n) else { throw RFBError("session question") }
            guard left >= 2 + n else { return false }
            guard u16(2) == 1, let answer = Apple.sessionAnswer(u32(4)) else { throw RFBError("this Mac offers no session to look at") }
            at += 2 + n; out += answer; waitsForPerson = true; state = .sessionAnswer
        case .sessionAnswer:
            guard left >= 2 else { return false }; let n = u16(0); guard (3...4096).contains(n) else { throw RFBError("session answer") }
            guard left >= 2 + n else { return false }
            guard u16(2) == 1, u8(4) == 0 else { throw RFBError("the person at the Mac said no") }
            at += 2 + n; waitsForPerson = false; startMac()
        case .login:
            // Nothing is due from the server while the user is asked.
            guard left <= 1 << 20 else { throw RFBError("the server sent data nobody asked for") }; return false
        case .result:
            guard left >= 4 else { return false }
            let ok = u32(0) == 0; at += 4
            if ok { out.append(1); state = .serverInit }          // 1 = shared: whoever is on already stays
            else if minor < 8 { throw RFBError("wrong password", refused: true) } else { loginRefused = loginSent; state = .reason }
        case .reason:
            guard left >= 4 else { return false }; guard u32(0) <= 1 << 16 else { throw RFBError("message length") }
            guard left >= 4 + u32(0) else { return false }
            let why = String(decoding: buf[(at + 4)..<(at + 4 + min(u32(0), 300))], as: UTF8.self).filter { !$0.isNewline }
            throw RFBError(!why.isEmpty ? why : loginRefused ? "wrong password" : "the server refused the connection", refused: loginRefused)
        case .serverInit:
            guard left >= 24 else { return false }; guard u32(20) <= 1 << 16 else { throw RFBError("name length") }
            guard left >= 24 + u32(20) else { return false }
            let w = u16(0), h = u16(2)
            // A Mac puts 22 bytes before the name: what it can do, and whether it has a question first.
            let own = macKey != nil && u32(20) >= 22, flags = own ? u32(26) : 0
            macKnows = own ? Array(buf[(at + 30)..<(at + 46)]) : []
            name = String(decoding: buf[(at + 24 + (own ? 22 : 0))..<(at + 24 + u32(20))], as: UTF8.self)
            at += 24 + u32(20); try resize(w, h)
            if macKey != nil { if flags & 4 != 0 { state = .sessionQuestion } else { startMac() }; return true }
            out += [0, 0, 0, 0, 32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0]   // BGRX, little endian
            // -308 ExtendedDesktopSize, -223 DesktopSize, -224 LastRect, -258 QEMU extended key
            let list = encodings.map(\.rawValue) + [-308, -223, -224, -258, -239]
            out += [2, 0]; put16(list.count); for e in list { put32(Int(UInt32(bitPattern: e))) }
            ready = true; state = .message; request(incremental: false)
        case .message:
            guard left >= 1 else { return false }
            switch u8(0) {
            case 0:
                guard left >= 4 else { return false }; sizes = 0
                let n = u16(2); at += 4; requested = false
                // Ask for the next one before decoding this: one round trip less per frame. Not a Mac: it loses a request
                // that comes while it is still sending, and stands still (seen on slow links by others).
                if !paused, farEnd == .pc { request(incremental: true) }
                if n == 0 { finish() } else { state = .rect(n) }
            case 1: guard left >= 6, left >= 6 + u16(4) * 6 else { return false }; at += 6 + u16(4) * 6
            case 2: at += 1
            case 3:
                guard left >= 8 else { return false }
                let n = u32(4)
                // More text than we take: let it pass by, the session is worth more than the clipboard.
                if n > 16 << 20 { holdsOurText = false; ours = nil; at += 8; state = .skip(n); if acted { fromThere = nil; onCopied?() }; return true }
                guard left >= 8 + n else { return false }
                let s = String(bytes: buf[(at + 8)..<(at + 8 + n)], encoding: .isoLatin1) ?? ""
                at += 8 + n; holdsOurText = false; ours = nil
                if acted { fromThere = s; onCopied?(); onClipboard?(s) }
            case 20 where macKey != nil:                              // the Mac says something changed: 2 = the clipboard
                guard left >= 4, left >= 4 + u16(2) else { return false }
                if u16(2) >= 4, videoOffered { if u16(6) == 5 { videoSleeps = true; videoWakes = nil; portsOwed = false } else if u16(6) == 6, videoSleeps { videoWakes = clock(); portsOwed = true } }
                if u16(2) >= 4, u16(6) == 2, acted, opener != nil { post(Apple.askClipboard) }
                at += 4 + u16(2); armIfDue()
            case 31 where macKey != nil:
                guard left >= 16 else { return false }
                let whole = u32(8), n = u32(12)
                // A film was copied: let it pass by.
                if n > 16 << 20 || whole > 64 << 20 { holdsOurText = false; ours = nil; at += 16; state = .skip(n); if acted { fromThere = nil; onCopied?() }; return true }
                guard left >= 16 + n else { return false }
                let s = whole == 0 || n == 0 ? nil : try? buf.withUnsafeBufferPointer { b in try Inflate.whole(UnsafeBufferPointer(rebasing: b[(at + 16)..<(at + 16 + n)]), limit: whole) { Apple.text($0) } }
                at += 16 + n
                guard s == nil || s != ours else { return true }          // our own text come back
                holdsOurText = false; ours = nil; if acted { fromThere = s; onCopied?(); if let s { onClipboard?(s) } }
            default:
                // Records end where messages do: what is not known goes with its record.
                guard opener != nil else { throw RFBError("unknown message \(u8(0))") }
                at = buf.count; return false
            }
        case .rect(let n): return try rect(n)
        case .skip(let n):
            let k = min(n, left); at += k; state = k == n ? .message : .skip(n - k); return k == n
        }
        return true
    }

    // MARK: High Performance

    /// 1 or 4: a Mac that takes our video offer sends its screen as video in that many strips. 0 = rectangles only.
    private var videoStrips: Int
    /// To be offered as soon as its sockets are open: then `offerVideo`, else `noVideo`. A new one follows a new screen size.
    public private(set) var videoPlan: VideoPlan?
    /// An offer went out: whatever ends the video now, rectangles come only from a new connection.
    public private(set) var videoOffered = false
    /// The Mac said no to the offer.
    public private(set) var videoRefused: MediaRefusal?
    public func offerVideo() {
        guard let p = videoPlan, videoStrips > 0 else { return }
        if !videoOffered { post(Apple.encodings([Apple.Enc.media] + Apple.standard)) }
        videoOffered = true; post(p.offer.message)
    }
    public func noVideo() { if !videoOffered { videoStrips = 0; videoPlan = nil } }
    /// The Mac hangs up on a viewer that is silent for a minute, and video needs no word from us.
    public func stayAlive() { if opener != nil { post { out += [3, 1, 0, 0, 0, 0]; put16(fb.width); put16(fb.height) } } }
    /// Not before the first picture: with video on the list none would come.
    private func planVideo() {
        guard videoStrips > 0, !videoSleeps, let l = armed, opener != nil, (l.width, l.height) == (fb.width, fb.height) else { return }
        if let p = videoPlan, (p.width, p.height) == (l.width, l.height), videoDisplay == l.display { return }
        guard let o = try? MediaOffer(strips: videoStrips, sources: videoPlan?.offer.sources) else { return noVideo() }
        videoDisplay = l.display; videoRefused = nil; videoPlan = VideoPlan(number: (videoPlan?.number ?? 0) + 1, offer: o, width: l.width, height: l.height)
    }
    private var videoDisplay = 0
    /// Its display is dark: no picture comes and none is due, and no offer goes out.
    public private(set) var videoSleeps = false
    private var videoWakes: Double?
    /// The ports have not been named since the display woke; late ones count too.
    private var portsOwed = false
    /// The display woke and the Mac did not ask for an offer: it has stayed as it was.
    public func videoTurn() {
        guard let t = videoWakes, clock() - t >= 3 else { return }
        videoWakes = nil; videoSleeps = false; planVideo()
    }

    // MARK: a Mac

    private func beginProof() -> Bool { srp = AppleSRP(group: group); out += srp!.takeOutput(); state = .srp; return true }
    /// `go` at once, or after `trust` where a server that used to prove itself does not.
    private func known(_ go: @escaping () -> Void) -> Bool {
        guard provesItself else { go(); return true }
        unproven = go; fingerprint = Self.noProof; state = .login; return false
    }
    /// The owner knows this Mac's key, or has been asked. Only now a name is asked for and sent.
    public func trust() {
        if let go = unproven {
            unproven = nil; go()
            // What it sent behind its choice is still waiting.
            do { while shouldStop?() != true, try step() {} } catch { failure = error }
            return
        }
        guard let srp, srp.waitsForOwner else { return }
        ask(.userAndPassword) { [unowned self] u, pw in
            do { try srp.proceed(user: u, password: pw); out += srp.takeOutput() } catch { failure = error }
            password = nil; state = .srp
        }
    }
    /// What the Mac understands, one bit a message.
    private var macKnows: [UInt8] = []
    func macTakes(_ m: Int) -> Bool { macKnows.count == 16 && macKnows[m / 8] & (0x80 >> (m % 8)) != 0 }

    private func startMac() {
        out += Apple.viewer + Apple.encrypt + Apple.control + Apple.encodings(Apple.standard); state = .message
    }
    private func arm() { post { out += [3, 0, 0, 0, 0, 0]; put16(fb.width); put16(fb.height) }; post(Apple.automatic(fb.width, fb.height)) }
    /// The updates stop at a login, a lock, another user; a layout is the sign of it, even with nothing changed in it. A Mac
    /// that answers each request with the same layout must not keep us at it; but the last one of a burst has to be answered
    /// too, a moment later, or the picture stands still for good.
    private func arm(same: Bool) {
        let now = clock(); armedAgain = same && now - armedAt < 2 ? armedAgain + 1 : 0
        if armedAgain < 3 { armedAt = now; armLater = false; if !paused { arm() } } else { armLater = true }
    }
    /// The Mac gives a sign of life every two seconds, so this comes round.
    private func armIfDue() {
        guard armLater, clock() - armedAt >= 1 else { return }
        armLater = false; armedAt = clock(); if !paused { arm() }
    }
    private var armLater = false
    /// Logged in with a key of its own, and the session is not encrypted yet: this must not last, whatever it sends.
    public var mustEncrypt: Bool { if macKey != nil, opener == nil { if case .message = state { return true }; if case .rect = state { return true }; if case .skip = state { return true } }; return false }

    /// None, else the Mac login when a user is known (or nothing else is on offer), else the VNC password.
    static func choose(_ offered: [UInt8], hasUser: Bool) -> Int? {
        if offered.contains(1) { return 1 }
        if offered.contains(30), hasUser || !offered.contains(2) { return 30 }
        return offered.contains(2) ? 2 : nil
    }
    private func begin(_ t: Int) {
        switch t {
        case 1: if minor == 8 { state = .result } else { out.append(1); state = .serverInit }
        case 2: state = .vncChallenge
        default: state = .appleLogin; usedMacLogin = true; if !trustsMacLogin { password = nil }
        }
    }
    /// With the saved login at once, else through `wantsLogin`.
    private func ask(_ need: LoginNeed, _ then: @escaping (String, String) -> Void) {
        if let password, need == .password || !user.isEmpty { loginSent = true; then(user, password) } else { state = .login; pendingLogin = then; wantsLogin = need }
    }
    public func login(user u: String, password pw: String) {
        guard let then = pendingLogin else { return }
        pendingLogin = nil; wantsLogin = nil; loginSent = true; then(u, pw)
    }

    private func rect(_ remaining: Int) throws -> Bool {
        guard left >= 12 else { return false }
        let r = Rect(u16(0), u16(2), u16(4), u16(6)), enc = Int32(truncatingIfNeeded: u32(8))
        var used = 12
        if macKey != nil, opener == nil {
            // Nothing but the keys is taken before the session is encrypted.
            guard enc == Apple.Enc.key else { throw RFBError("this Mac did not encrypt the session") }
            guard left >= 48 else { return false }
            let k = try AppleRecords.keys(change: Array(buf[(at + 12)..<(at + 48)]), loginKey: macKey!)
            out += Apple.encrypted; sealer = try .init(k); opener = try .init(k); at += 48; rest = Array(buf[at...]); at = buf.count
            updates = 0; state = remaining > 1 ? .rect(remaining - 1) : .message; ready = true; armed = nil
            post(Apple.pixels); post(Apple.encodings(Apple.standard)); post(Apple.watchClipboard); arm()
            return false
        }
        func inside() throws { guard r.x + r.w <= fb.width, r.y + r.h <= fb.height else { throw RFBError("rectangle outside the screen") } }
        switch enc {
        case 0:
            try inside(); guard left >= 12 + r.area * 4 else { return false }
            lock.lock(); defer { lock.unlock() }
            buf.withUnsafeBytes { b in
                for j in 0..<r.h { memcpy(fb.px + (r.y + j) * fb.width + r.x, b.baseAddress! + at + 12 + j * r.w * 4, r.w * 4) }
            }
            used += r.area * 4; partial.add(r)
        case 1:
            guard left >= 16 else { return false }; try inside()
            let sx = u16(12), sy = u16(14)
            guard sx + r.w <= fb.width, sy + r.h <= fb.height else { throw RFBError("copy from outside the screen") }
            lock.lock(); fb.move(from: sx, sy, to: r); partial.add(r); lock.unlock(); used += 4
        case 16:
            guard left >= 16 else { return false }; try inside()
            let n = u32(12); guard n <= r.area * 5 + 65536 else { throw RFBError("ZRLE: length") }
            guard left >= 16 + n else { return false }
            try buf.withUnsafeBufferPointer { try zrle.decode(UnsafeBufferPointer(rebasing: $0[(at + 16)..<(at + 16 + n)]), r, into: fb, lock: lock) }
            used += 4 + n; partial.add(r)
        case Apple.Enc.zlib:
            guard left >= 16 else { return false }; try inside()
            let n = u32(12); guard n <= r.area * 5 + 65536 else { throw RFBError("zlib: length") }
            guard left >= 16 + n else { return false }
            try buf.withUnsafeBufferPointer { b in
                let p = try zlib.append(UnsafeBufferPointer(rebasing: b[(at + 16)..<(at + 16 + n)]), limit: r.area * 4)
                guard p.count == r.area * 4 else { throw RFBError("zlib: size") }
                lock.lock(); defer { lock.unlock() }
                for j in 0..<r.h where r.w > 0 { memcpy(fb.px + (r.y + j) * fb.width + r.x, p.baseAddress! + j * r.w * 4, r.w * 4) }
            }
            used += 4 + n; partial.add(r)
        case -239:                                                    // colours, then a bit a pixel: seen or not
            let mask = (r.w + 7) / 8 * r.h; guard r.w <= PointerShape.most, r.h <= PointerShape.most else { throw RFBError("pointer size") }
            guard left >= 12 + r.area * 4 + mask else { return false }
            var px = Array(buf[(at + 12)..<(at + 12 + r.area * 4)]); let m = at + 12 + r.area * 4
            for y in 0..<r.h { for x in 0..<r.w { let i = (y * r.w + x) * 4; if buf[m + y * ((r.w + 7) / 8) + x / 8] & (0x80 >> (x % 8)) != 0 { px[i + 3] = 255 } else { for k in 0..<4 { px[i + k] = 0 } } } }
            used += r.area * 4 + mask; show(PointerShape(width: r.w, height: r.h, hotX: r.x, hotY: r.y, pixels: px))
        case Apple.Enc.cursor where macKey != nil:
            guard left >= 20 else { return false }
            let id = u32(12), n = u32(16); guard n <= 2 << 20, r.w <= PointerShape.most, r.h <= PointerShape.most else { throw RFBError("pointer size") }
            guard left >= 20 + n else { return false }
            if n == 0 { if let s = shapes[id] { show(s) } }
            else if let s = try? buf.withUnsafeBufferPointer({ b in try Inflate.whole(UnsafeBufferPointer(rebasing: b[(at + 20)..<(at + 20 + n)]), limit: r.area * 5) { Apple.pointer(r, $0) } }) {
                if shapes.updateValue(s, forKey: id) == nil { shapeOrder.append(id); if shapeOrder.count > 64 { shapes[shapeOrder.removeFirst()] = nil } }
                show(s)
            }
            used += 8 + n
        case Apple.Enc.place where macKey != nil: break                // where the pointer is: only for lookers-on
        case Apple.Enc.key where macKey != nil:                         // new keys: from the next record on
            guard left >= 48 else { return false }
            let k = try AppleRecords.keys(change: Array(buf[(at + 12)..<(at + 48)]), loginKey: macKey!)
            post(Apple.encrypted); try sealer!.change(to: k); try opener!.change(to: k); used += 36
        case Apple.Enc.layout where macKey != nil:
            guard left >= 14, left >= 14 + u16(12) else { return false }
            let l = try Apple.layout(Array(buf[(at + 14)..<(at + 14 + u16(12))])); used += 2 + u16(12)
            if l.width != fb.width || l.height != fb.height { try resize(l.width, l.height); resized = false }
            let same = l == armed; armed = l; arm(same: same); if videoOffered || videoPlan != nil { planVideo() }
        case Apple.Enc.media where videoOffered:
            guard left >= 14, left >= 14 + u16(12) else { return false }
            switch try? MediaNotice(Array(buf[(at + 12)..<(at + 14 + u16(12))])) {
            case .refused(let why)?: videoRefused = why
            // Behind a wake the Mac has let go of its video and waits for an offer, though nothing else is new.
            case .ready? where portsOwed: portsOwed = false; videoSleeps = false; videoWakes = nil; videoDisplay = -1; planVideo()
            default: break
            }
            used += 2 + u16(12)
        case Apple.Enc.input, Apple.Enc.keysyms, Apple.Enc.model, Apple.Enc.media:
            guard macKey != nil else { throw RFBError("unknown encoding \(enc)") }
            guard left >= 14, left >= 14 + u16(12) else { return false }; used += 2 + u16(12)
        case -223:
            let same = r.w == fb.width && r.h == fb.height; try resize(r.w, r.h); if macKey != nil { resized = false; arm(same: same) }
        case -308:
            guard left >= 16, left >= 16 + u8(12) * 16 else { return false }
            used += 4 + u8(12) * 16
            if r.w != fb.width || r.h != fb.height { try resize(r.w, r.h) }
        case -224: at += 12; rects += 1; finish(); return true
        case -258: extendedKeys = true
        default:
            guard opener != nil else { throw RFBError("unknown encoding \(enc)") }
            at = buf.count; finish(); return false                   // with the record it is in
        }
        at += used; rects += 1
        if remaining > 1 { state = .rect(remaining - 1) } else { finish() }
        return true
    }

    private func finish() {
        updates += 1; state = .message; let pixels = !partial.isEmpty; lock.lock(); dirty.add(partial); partial.clear(); lock.unlock()
        if pixels, videoStrips > 0, videoPlan == nil { planVideo() }
        armIfDue()
        // The request already on its way named the old size: a screen that grew would stay blank outside it.
        if resized { requested = false; if !paused { resized = false; request(incremental: false) } }
        else if farEnd == .mac, !paused { request(incremental: true) }
    }
    private func show(_ s: PointerShape) {
        var s = s; s.hotX = max(0, min(s.hotX, s.width - 1)); s.hotY = max(0, min(s.hotY, s.height - 1)); lock.lock(); pointerShape = s; pointerShapes += 1; lock.unlock() }
    /// As in RDPClient: before a key or a click, a clipboard that comes is not the user's copy.
    private var acted = false, shiftDown = false
    private var resized = false, sizes = 0

    private func resize(_ w: Int, _ h: Int) throws {
        // All the screens of a Mac are one here: two of 6K, or three of 5K, side by side.
        guard w > 0, h > 0, w * h <= 1 << 26 else { throw RFBError("screen size \(w)x\(h)") }
        if w == fb.width, h == fb.height, ready { return }
        // A new picture is 256 MB at worst: a handful in one update is no honest server.
        sizes += 1; guard sizes <= 4 else { throw RFBError("too many screen sizes in one update") }
        lock.lock(); fb = Framebuffer(width: w, height: h); dirty.clear(); partial.clear(); dirty.add(Rect(0, 0, w, h)); lock.unlock(); resized = ready
    }
    private func request(incremental: Bool) {
        guard !requested, macKey == nil else { return }               // a Mac's own session sends by itself (`arm`)
        requested = true
        out += [3, incremental ? 1 : 0]; put16(0); put16(0); put16(fb.width); put16(fb.height)
    }
    public func setPaused(_ p: Bool) {
        paused = p
        if opener != nil { if !p { armedAgain = 0; armLater = false; arm() }; return }
        // A Mac loses a request that comes while it is sending; the end of this update asks.
        if farEnd == .mac, case .rect = state { return }
        if !p, ready, !requested { request(incremental: !resized); resized = false } }
    public func key(_ k: RemoteKey, down: Bool) {
        guard ready else { return }
        acted = true
        if k == .shift { shiftDown = down }
        // A Mac takes Alt for its Command key; its Option is Meta.
        let sym = farEnd == .mac && k == .alt ? 0xFFE7 : shiftDown ? KeyPlan.shiftedSym(k.keysym) : k.keysym
        post { if extendedKeys { out += [255, 0]; put16(down ? 1 : 0); put32(Int(sym)); put32(Int(k.scancode)) }
        else { out += [4, down ? 1 : 0, 0, 0]; put32(Int(sym)) } }
    }
    /// A character with no key of its own: its X11 keysym (Latin-1 as it is, the rest at 0x01000000).
    public func text(_ s: String) {
        guard ready else { return }
        for u in s.unicodeScalars { let k = u.value < 0x20 ? 0xFF00 + u.value : u.value < 0x100 ? u.value : 0x0100_0000 + u.value; for d in [1, 0] as [UInt8] { post { out += [4, d, 0, 0]; put32(Int(k)) } } }
    }
    private var held: UInt8 = 0
    public func wheel(x: Int, y: Int, dx: Int, dy: Int) {
        func turn(_ n: Int, _ up: UInt8, _ down: UInt8) { let b = n > 0 ? up : down; for _ in 0..<min(abs(n) / 120, 10) { send(x, y, held | b); send(x, y, held) } }
        turn(dy, 8, 16); turn(dx, 32, 64)
    }
    public var takesScroll: Bool { opener != nil && macTakes(0x17) }
    public func scroll(x: Int, y: Int, _ s: Scroll) {
        if takesScroll { post(s.message(at: max(0, min(x, fb.width - 1)), max(0, min(y, fb.height - 1)))) }
    }
    private var fromThere: String?, ours: String?
    public private(set) var holdsOurText = false
    /// VNC's clipboard is Latin-1: text it cannot carry is refused rather than sent as question marks.
    public func offerClipboard(_ s: String, then: @escaping () -> Void) -> Bool {
        if opener != nil {
            guard s.utf8.count < 4 << 20 else { return false }
            if s != fromThere { fromThere = nil; ours = s; holdsOurText = true; post(Apple.clipboard(s)) }
            then(); return true
        }
        if s != fromThere {                                      // its own text: it still has the original
            guard ready, let d = s.plainLines.data(using: .isoLatin1), d.count < 4 << 20 else { return false }
            fromThere = nil; holdsOurText = true; out += [6, 0, 0, 0]; put32(d.count); out += d
        }
        then(); return true
    }
    public func pointer(x: Int, y: Int, buttons: UInt8) { if buttons != 0, ready { acted = true }; held = buttons; send(x, y, buttons) }
    private func send(_ x: Int, _ y: Int, _ b: UInt8) {
        guard ready else { return }
        // A Mac counts right before middle.
        let buttons = speaksMac ? b & ~6 | (b & 2) << 1 | (b & 4) >> 1 : b
        post { out += [5, buttons]; put16(max(0, min(x, fb.width - 1))); put16(max(0, min(y, fb.height - 1))) }
    }
}
