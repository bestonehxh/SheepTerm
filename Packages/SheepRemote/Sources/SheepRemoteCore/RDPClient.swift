import Foundation

/// RDP client core, sans I/O (MS-RDPBCGR). The owner moves bytes, and does TLS when asked:
/// feed → takeOutput; when `wantsTLS` turns true, flush, handshake, call `tlsReady`, then go on over TLS.
/// Works the same over a socket and over an SSH channel.
public final class RDPClient: RemoteEngine {
    public struct Config: Sendable {
        public var host, user, domain: String, password: String?, width, height, scale: Int, clientName = "Mac"
        /// The graphics pipeline; off after it failed once with this server.
        public var graphics = true
        /// `width` x `height` in real pixels; `scale` = the desktop's zoom in percent (200 on a Retina screen).
        public init(host: String, user: String, password: String?, domain: String = "", width: Int, height: Int, scale: Int = 100) {
            self.host = host; self.user = user; self.password = password; self.domain = domain; self.width = width; self.height = height; self.scale = scale
            RDPClient.splitDomain(&self)
        }
    }
    /// `DOMAIN\\user` as people type it; a UPN (`user@corp.com`) goes whole.
    static func splitDomain(_ c: inout Config) {
        guard c.domain.isEmpty, let i = c.user.firstIndex(of: "\\") else { return }
        c.domain = String(c.user[..<i]); c.user = String(c.user[c.user.index(after: i)...])
    }
    public let farEnd = KeyPlan.Target.pc, textPace = 40, maxText = 8 << 20
    public var onClipboard: ((String) -> Void)?, onCopied: (() -> Void)?
    public var shouldStop: (() -> Bool)?
    public private(set) var wantsLogin: LoginNeed?
    public let lock = NSLock()
    public private(set) var fb: Framebuffer, dirty = Dirty(), updates = 0, bytes = 0, ready = false, wantsTLS = false, usedNLA = false
    public private(set) var log: [String] = [], codecs: [String: Int] = [:]
    /// Seconds spent on what came in, the longest at once, and from something the user did to the next picture.
    public private(set) var busy = 0.0, slowest = 0.0, waited = 0.0, replies = 0
    private var actedAt: Double?
    /// How often the far end began its screen anew.
    public var resets: Int { graphics?.resets ?? 0 }
    private enum State { case x224, tls, nla, mcs, attach, join, license, active }
    private var state = State.x224, cfg: Config
    private var buf: [UInt8] = [], at = 0, out: [UInt8] = []
    private(set) var credssp: CredSSP?   // read by the tests, which play the server
    private var selected = 0, user = 0, io = 1003, joins: [Int] = [], share = 0
    private lazy var lic = License(user: cfg.user, machine: cfg.clientName)
    private var frag: [UInt8] = [], fragType = -1, scratch: [UInt8] = [], deep: [UInt32] = [], buttons: UInt8 = 0

    public init(_ c: Config) {
        cfg = c; fb = Framebuffer(width: c.width, height: c.height)
        var o = Out([3, 0, 0, 19, 14, 0xE0, 0, 0, 0, 0, 0, 1, 0, 8, 0]); o.le32(3); out = o.b
    }
    /// Call until empty, and give each piece to TLS as a write of its own: Windows reads the last CredSSP
    /// message record by record, and whatever shares its record is lost with it.
    public func takeOutput() -> [UInt8] {
        let n = cut > 0 ? cut : out.count; cut = 0; defer { out.removeFirst(n) }; return Array(out[..<n])
    }
    private var cut = 0
    public func takeDirty() -> Dirty { defer { dirty.clear() }; return dirty }

    /// `publicKey` = the certificate's SubjectPublicKey, which NLA binds the password to.
    public func tlsReady(publicKey: [UInt8]) {
        wantsTLS = false; serverKey = publicKey
        if cfg.user.isEmpty || cfg.password == nil { wantsLogin = .userAndPassword } else { logOn() }
    }
    public func login(user: String, password: String) {
        guard wantsLogin != nil else { return }
        wantsLogin = nil; cfg.user = user; cfg.password = password
        if user.contains("\\") { cfg.domain = "" }                 // the domain of the name given at first is not the user's part of this one
        RDPClient.splitDomain(&cfg); logOn()
    }
    /// Always false: every "no" of RDP ends the connection itself, with its reason.
    public let loginRefused = false
    public private(set) var loginSent = false
    private var serverKey: [UInt8] = []
    private func logOn() {
        loginSent = true
        if selected == 2 {
            state = .nla; usedNLA = true
            credssp = CredSSP(NTLM(user: cfg.user, password: cfg.password ?? "", domain: cfg.domain, host: cfg.host), publicKey: serverKey); out += credssp!.start()
        } else { sendConnectInitial() }
    }

    public func feed(_ data: UnsafeBufferPointer<UInt8>) throws {
        bytes += data.count
        if at > 0 { buf.removeFirst(at); at = 0 }
        buf.append(contentsOf: data)
        let t = clock(); while !wantsTLS, shouldStop?() != true, let m = try next() { try handle(m) }
        let took = clock() - t; busy += took; slowest = max(slowest, took)
        // Whatever came in clear behind the answer must not be read later as if TLS had carried it.
        if wantsTLS, at != buf.count { throw RDPError("the server sent data before TLS") }
    }

    /// One whole PDU. TPKT and fast path are told apart by the first byte, CredSSP by the state.
    private func next() throws -> [UInt8]? {
        let left = buf.count - at; guard left >= 4 else { return nil }
        var n: Int
        if state == .nla {
            guard buf[at] == 0x30 else { throw RDPError("CredSSP: unexpected answer") }
            let f = Int(buf[at + 1])
            if f < 128 { n = 2 + f } else { let k = f & 127; guard (1...2).contains(k) else { throw RDPError("CredSSP: length") }; n = 2 + k + buf[(at + 2)..<(at + 2 + k)].reduce(0) { $0 << 8 | Int($1) } }
        } else if buf[at] == 3 { n = Int(buf[at + 2]) << 8 | Int(buf[at + 3]); guard n >= 7 else { throw RDPError("TPKT length") } }
        else if buf[at] & 3 == 0, state == .active || state == .license { n = Int(buf[at + 1]); if n & 128 != 0 { n = (n & 127) << 8 | Int(buf[at + 2]) }; guard n >= 3 else { throw RDPError("fast-path length") } }
        else { throw RDPError("not an RDP server") }
        guard left >= n else { return nil }
        defer { at += n }; return Array(buf[at..<(at + n)])
    }

    /// What arrived in which state; sizes and message numbers only, never contents.
    public var trace: ((String) -> Void)?
    private func handle(_ m: [UInt8]) throws {
        if state != .active { trace?("\(state) <- \(m.count) bytes, first \(m.prefix(state == .nla ? 2 : 12).map { String($0, radix: 16) })") }
        var r = In(m)
        if state == .nla { let a = try credssp!.receive(m); trace?("nla -> \(a.send.count) bytes, done \(a.done)"); out += a.send; if a.done { credssp = nil; cut = out.count; sendConnectInitial() }; return }
        if m[0] != 3 { return try fastPath(m) }
        try r.skip(4)
        if state == .x224 {
            try r.skip(1); guard try r.u8() & 0xF0 == 0xD0 else { throw RDPError("connection refused") }
            try r.skip(5)
            if r.left >= 8 {
                let t = try r.u8(); try r.skip(3); let v = try r.le32()
                if t == 3 { throw RDPError(v == 5 ? "the server insists on NLA" : v == 1 ? "the server insists on TLS" : "security negotiation failed (\(v))") }
                selected = v
            }
            guard selected == 1 || selected == 2 else { throw RDPError("the server only offers RDP's old encryption") }
            log.append("security: \(selected == 2 ? "NLA" : "TLS")"); state = .tls; wantsTLS = true; return
        }
        try r.skip(3)                                              // X.224 data header
        if state == .mcs { return try connectResponse(m) }
        let op = try r.u8() >> 2
        switch op {
        case 11:                                                    // attach user confirm
            guard state == .attach, try r.u8() == 0 else { throw RDPError("attach refused") }
            user = try r.be16() + 1001; joins = [user, io] + (clip > 0 ? [clip] : []) + (dyn > 0 ? [dyn] : []); state = .join; sendJoin()
        case 15:
            guard state == .join, try r.u8() == 0 else { throw RDPError("channel refused") }
            joins.removeFirst(); if joins.isEmpty { state = .license; sendInfo() } else { sendJoin() }
        case 26:
            try r.skip(2); let ch = try r.be16(); try r.skip(1)
            var n = try r.u8(); if n & 128 != 0 { n = (n & 127) << 8 | (try r.u8()) }
            var d = try r.sub(n); if ch == clip, state == .active { return try clipboardChunk(&d) }; if ch == dyn, state == .active { return try dynamicChunk(&d) }
            guard ch == io, state == .license || state == .active else { return }
            if state == .license { try license(&d) } else { while d.left >= 6 { let n = (try In(d.b, d.at, d.end).peek16()); if n < 6 || n > d.left { break }; var one = try d.sub(n); try shareControl(&one) } }
        case 8: throw RDPError("the server ended the session")
        default: throw RDPError("MCS message \(op)")
        }
    }

    // MARK: connection sequence
    private func tpkt(_ body: [UInt8]) { var o = Out([3, 0]); o.be16(body.count + 7); o.raw([2, 0xF0, 0x80]); out += o.b + body }
    private func send(_ body: [UInt8], on channel: Int? = nil) { var o = Out([0x64]); o.be16(user - 1001); o.be16(channel ?? io); o.u8(0x70); o.be16(body.count | 0x8000); tpkt(o.b + body) }
    private func sendJoin() { var o = Out([0x38]); o.be16(user - 1001); o.be16(joins[0]); tpkt(o.b) }

    static func clientData(_ c: Config, selected: Int) -> [UInt8] {
        var k = Out(); k.le32(0x0008_000C); k.le16(c.width); k.le16(c.height); k.le16(0xCA01); k.le16(0xAA03); k.le32(0x409); k.le32(22621)
        k.fixed(c.clientName, 32); k.le32(4); k.le32(0); k.le32(12); k.zero(64); k.le16(0xCA01); k.le16(1); k.le32(0); k.le16(24); k.le16(0x0F)
        k.le16(0x0001 | 0x0002 | 0x0020 | (c.graphics ? 0x0100 : 0))                       // error info, 32 bpp, connection type, graphics pipeline
        k.zero(64); k.u8(6); k.u8(0); k.le32(selected); k.le32(0); k.le32(0); k.le16(0); k.le32(c.scale); k.le32(c.scale >= 180 ? 180 : c.scale >= 140 ? 140 : 100)
        func block(_ t: Int, _ b: [UInt8]) -> [UInt8] { var o = Out(); o.le16(t); o.le16(b.count + 4); return o.b + b }
        return block(0xC001, k.b) + block(0xC004, [0x0D, 0, 0, 0, 0, 0, 0, 0]) + block(0xC002, [UInt8](repeating: 0, count: 8)) + block(0xC003, [2, 0, 0, 0] + Array("cliprdr\0".utf8) + [0, 0, 0, 0xC0] + Array("drdynvc\0".utf8) + [0, 0, 0, 0xC0])
    }
    static func connectInitial(_ data: [UInt8]) -> [UInt8] {
        func per(_ n: Int) -> [UInt8] { [UInt8(0x80 | n >> 8), UInt8(n & 255)] }
        let create: [UInt8] = [0, 8, 0, 16, 0, 1, 0xC0, 0] + Array("Duca".utf8) + per(data.count) + data
        let gcc: [UInt8] = [0, 5, 0, 0x14, 0x7C, 0, 1] + per(create.count) + create
        func params(_ v: [Int]) -> [UInt8] { der(0x30, v.flatMap { der(2, $0 < 128 ? [UInt8($0)] : $0 < 256 ? [0, UInt8($0)] : [UInt8($0 >> 8), UInt8($0 & 255)]) }) }
        let c = der(4, [1]) + der(4, [1]) + der(1, [255]) + params([34, 2, 0, 1, 0, 1, 65535, 2]) + params([1, 1, 1, 1, 0, 1, 1056, 2]) + params([65535, 64535, 65535, 1, 0, 1, 65535, 2]) + der(4, gcc)
        return [0x7F] + der(0x65, c)
    }
    private func sendConnectInitial() { tpkt(RDPClient.connectInitial(RDPClient.clientData(cfg, selected: selected))); state = .mcs }

    private func connectResponse(_ m: [UInt8]) throws {
        var r = In(m); try r.skip(7); guard try r.u8() == 0x7F else { throw RDPError("MCS: no connect response") }
        var c = try r.der(0x66), res = try c.der(10); guard try res.u8() == 0 else { throw RDPError("MCS: connection refused") }
        _ = try c.der(2); _ = try c.der(0x30); var g = try c.der(4)
        let tag = Array("McDn".utf8); while g.left >= 4, Array(g.b[g.at..<(g.at + 4)]) != tag { g.at += 1 }
        try g.skip(4); let l = try g.u8(); if l & 128 != 0 { try g.skip(1) }
        while g.left >= 4 {
            let t = try g.le16(), n = try g.le16(); var b = try g.sub(n - 4)
            if t == 0x0C03 { io = try b.le16(); let n = try b.le16(); if n > 0 { clip = try b.le16() }; if n > 1 { dyn = try b.le16() } } else if t == 0x0C02 { guard try b.le32() == 0 else { throw RDPError("the server wants RDP encryption inside TLS") } }
        }
        tpkt([4, 1, 0, 1, 0]); tpkt([0x28]); state = .attach
    }

    private func sendInfo() {
        var o = Out(); o.le32(0x40)                                     // SEC_INFO_PKT
        let s = [cfg.domain, cfg.user, cfg.password ?? "", "", ""].map(utf16)
        // mouse, no Ctrl+Alt+Del, Unicode, maximised shell, logon notify, autologon, mouse wheel, no audio
        o.le32(0); o.le32(0x1 | 0x2 | 0x8 | 0x10 | 0x20 | 0x40 | 0x100 | 0x20000 | 0x80000)
        for x in s { o.le16(x.count) }; for x in s { o.raw(x); o.zero(2) }
        o.le16(2); o.le16(2); o.zero(2); let dir = utf16("C:\\") ; o.le16(dir.count + 2); o.raw(dir); o.zero(2)
        o.zero(172); o.le32(0); o.le32(0x184); o.le16(0)                // time zone (UTC), session, smooth fonts and composition but no sliding menus, no cookie
        send(o.b)
    }

    private func license(_ d: inout In) throws {
        let flags = try d.le16(); try d.skip(2); guard flags & 0x80 != 0 else { throw RDPError("licensing expected") }
        let t = try d.u8(); try d.skip(3)
        let r = try lic.receive(t, &d); if let m = r.send { send(m) }; if r.done { state = .active }
    }

    private func shareControl(_ d: inout In) throws {
        try d.skip(2); let type = try d.le16() & 15; try d.skip(2); if !ready { trace?("share control \(type), \(d.left) bytes") }
        switch type {
        case 1:                                                         // demand active
            share = try d.le32(); let ln = try d.le16(); try d.skip(2); try d.skip(ln); let n = try d.le16(); try d.skip(2)
            var size: (Int, Int)?
            for _ in 0..<n { let t = try d.le16(), l = try d.le16(); var c = try d.sub(l - 4); if t == 2 { try c.skip(8); let w = try c.le16(), h = try c.le16(); if w > 0, h > 0, w * h <= 7680 * 4320 { size = (w, h) } } }
            if let size, size != (fb.width, fb.height) { resize(size.0, size.1); graphics?.showAll() }                       // once, however many it lists
            confirmActive(); for (t, b) in [(31, [1, 0, UInt8(1002 & 255), UInt8(1002 >> 8)]), (20, [4, 0, 0, 0, 0, 0, 0, 0]), (20, [1, 0, 0, 0, 0, 0, 0, 0]), (39, [0, 0, 0, 0, 3, 0, 50, 0])] as [(Int, [UInt8])] { shareData(t, b) }
        case 6: ready = false                                            // deactivate all: a new demand active follows
        case 10: throw RDPError("the server sends this user to another machine, which is not supported")
        case 7:
            try d.skip(8); let t = try d.u8(), comp = try d.u8(); try d.skip(2)
            guard comp & 0x20 == 0 else { throw RDPError("compressed data was not asked for") }
            if !ready { trace?("share data \(t)") }
            switch t {
            case 2: if try d.le16() == 1 { try bitmaps(&d); finish() }
            case 27: let k = try d.le16(); try d.skip(2); try pointers(k == 1 ? (try d.le32() == 0 ? 5 : 6) : k == 6 ? 9 : k == 7 ? 10 : k == 8 ? 11 : 8, &d)
            case 40: if !ready { ready = true; if paused || suppressed { setPaused(paused) }; log.append("session \(fb.width)x\(fb.height)"); input([[0x60]]); sizeCame() }
            case 47: let e = try d.le32(); if e != 0 { throw RDPError(RDPClient.reason(e)) }
            default: break
            }
        default: break
        }
    }
    static func reason(_ e: Int) -> String { switch e { case 1, 2, 11, 12: "signed out"; case 3: "disconnected after being idle"; case 4: "the time limit was reached"; case 7: "the server refused the connection"; case 9: "this account may not sign in over Remote Desktop"; case 5: "someone else connected to this session"; default: "the server closed the session (0x\(String(e, radix: 16)))" } }

    private func shareData(_ type: Int, _ body: [UInt8]) {
        var o = Out(); o.le16(18 + body.count); o.le16(0x17); o.le16(user); o.le32(share); o.u8(0); o.u8(1); o.le16(body.count + 4); o.u8(type); o.u8(0); o.le16(0); send(o.b + body)
    }

    private func confirmActive() {
        func cap(_ t: Int, _ f: (inout Out) -> Void) -> [UInt8] { var b = Out(); f(&b); var o = Out(); o.le16(t); o.le16(b.b.count + 4); return o.b + b.b }
        let caps: [[UInt8]] = [
            cap(1) { $0.le16(1); $0.le16(3); $0.le16(0x200); $0.le16(0); $0.le16(0); $0.le16(0x1 | 0x4 | 0x400); $0.le16(0); $0.le16(0); $0.le16(0); $0.u8(1); $0.u8(1) },
            cap(2) { $0.le16(32); $0.le16(1); $0.le16(1); $0.le16(1); $0.le16(fb.width); $0.le16(fb.height); $0.le16(0); $0.le16(1); $0.le16(1); $0.u8(0); $0.u8(0x08); $0.le16(1); $0.le16(0) },
            cap(3) { $0.zero(20); $0.le16(1); $0.le16(20); $0.le16(0); $0.le16(1); $0.le16(0); $0.le16(0x2A); $0.zero(32); $0.le16(0); $0.le16(0); $0.le32(0); $0.le32(230400); $0.le16(0); $0.le16(0); $0.le16(0); $0.le16(0) },
            cap(4) { $0.zero(36) },
            cap(8) { $0.le16(1); $0.le16(20); $0.le16(20) },
            cap(13) { $0.le16(0x1 | 0x4 | 0x10 | 0x20); $0.le16(0); $0.le32(0x409); $0.le32(4); $0.le32(0); $0.le32(12); $0.zero(64) },
            cap(15) { $0.le32(0) },
            cap(16) { $0.zero(48) },
            cap(17) { $0.zero(8) },
            cap(20) { $0.le32(0); $0.le32(0) },
            cap(12) { $0.le16(0); $0.le16(0) },
            cap(5) { $0.le16(0); $0.le16(0); $0.le16(2); $0.le16(2) },
            cap(7) { $0.zero(8) },
            cap(9) { $0.le16(user); $0.le16(0) },
            cap(14) { $0.le16(1); $0.le16(0) },
            cap(26) { $0.le32(fb.width * fb.height * 4 + 65536) },
        ]
        let all = caps.flatMap { $0 }, name = Array("SHEEPT\0".utf8)
        var o = Out(); o.le16(0); o.le16(0x13); o.le16(user); o.le32(share); o.le16(1002); o.le16(name.count); o.le16(all.count + 4); o.raw(name); o.le16(caps.count); o.le16(0); o.raw(all)
        o.b[0] = UInt8(o.b.count & 255); o.b[1] = UInt8(o.b.count >> 8); send(o.b)
    }
    private func resize(_ w: Int, _ h: Int) { guard w != fb.width || h != fb.height else { return }; lock.lock(); let old = fb; fb = Framebuffer(width: w, height: h); fb.take(old); dirty.clear(); partial.clear(); dirty.add(Rect(0, 0, w, h)); lock.unlock() }

    // MARK: picture
    private func fastPath(_ m: [UInt8]) throws {
        guard m[0] & 0xC0 == 0 else { throw RDPError("encrypted fast path inside TLS") }
        var r = In(m); try r.skip(m[1] & 128 != 0 ? 3 : 2); var painted = false
        while r.left > 0 {
            let h = try r.u8(), type = h & 15, f = h >> 4 & 3; if h >> 6 & 2 != 0, try r.u8() & 0x20 != 0 { throw RDPError("compressed data was not asked for") }
            let n = try r.le16()
            if f == 0 { var d = try r.sub(n); painted = try update(type, &d) || painted; continue }
            if f == 2 { frag = []; fragType = type }
            guard type == fragType, frag.count + n <= fb.width * fb.height * 4 + 65536 else { throw RDPError("fast path: fragments") }
            frag += try r.take(n)
            if f == 1 { var d = In(frag); painted = try update(type, &d) || painted; frag = []; fragType = -1 }
        }
        if painted { finish() }
    }
    private func update(_ type: Int, _ d: inout In) throws -> Bool {
        if type >= 5 { try pointers(type, &d); return false }
        guard type == 1, try d.le16() == 1 else { return false }; try bitmaps(&d); return true
    }
    private let shapes = Pointers()
    public private(set) var pointerShape: PointerShape?, pointerShapes = 0
    private func pointers(_ type: Int, _ d: inout In) throws {
        let s: PointerShape?
        switch type {
        case 5: s = PointerShape(width: 0, height: 0, hotX: 0, hotY: 0, pixels: [])
        case 6: s = nil
        case 9: s = try shapes.shape(&d, deep: false)
        case 10: s = try shapes.cached(&d)
        case 11: s = try shapes.shape(&d, deep: true)
        default: return                                                     // 8 = it moved the pointer: ours stays under the hand
        }
        lock.lock(); pointerShape = s; pointerShapes += 1; lock.unlock()
    }
    private var partial = Dirty()
    private func finish() { updates += 1; if let t = actedAt { actedAt = nil; let s = clock() - t; if s < 2 { replies += 1; waited += s } }; lock.lock(); fresh += 1; dirty.add(partial); partial.clear(); lock.unlock() }

    private func bitmaps(_ d: inout In) throws {
        for _ in 0..<(try d.le16()) {
            let l = try d.le16(), t = try d.le16(), rt = try d.le16(), bt = try d.le16(), w = try d.le16(), h = try d.le16(), bpp = try d.le16(), flags = try d.le16(), n = try d.le16()
            var b = try d.sub(n); if flags & 1 != 0, flags & 0x400 == 0 { try b.skip(8) }
            // One update can hold thousands of rectangles: a closed tab does not finish it, and none is decoded for pixels the screen has not got.
            if shouldStop?() == true { return }
            guard w <= fb.width + 64, h <= fb.height + 64 else { throw RDPError("bitmap larger than the screen") }
            guard l < fb.width, t < fb.height, rt >= l, bt >= t else { throw RDPError("bitmap outside the screen") }
            guard [15, 16, 24, 32].contains(bpp) else { throw RDPError("\(bpp)-bit colour is not supported") }
            let r = Rect(l, t, min(w, rt - l + 1, fb.width - l), min(h, bt - t + 1, fb.height - t))
            // The painter only tries the lock: it is held while pixels are put in place, not while they are unpacked, or a moving
            // picture was shown a few times a second.
            if bpp != 32 { codecs["\(bpp) bpp", default: 0] += 1; try Interleaved.decode(b.b, b.at, b.end, w: w, h: h, bpp: bpp, compressed: flags & 1 != 0, visible: r, into: fb, under: lock, scratch: &deep) }
            else if flags & 1 != 0 { codecs["planar", default: 0] += 1; try Planar.decode(b.b, b.at, b.end, w: w, h: h, visible: r, into: fb, under: lock, scratch: &scratch) }
            else {
                codecs["raw", default: 0] += 1; try b.need(w * h * 4); lock.lock(); defer { lock.unlock() }
                b.b.withUnsafeBytes { p in for y in 0..<r.h { let s = p.baseAddress! + b.at + (h - 1 - y) * w * 4, o = fb.px + (r.y + y) * fb.width + r.x; memcpy(o, s, r.w * 4); for x in 0..<r.w { o[x] |= 0xFF00_0000 } } }
            }
            lock.lock(); partial.add(r); lock.unlock()
        }
    }

    // MARK: dynamic channels: the graphics pipeline and the size of the screen
    private var dyn = 0, channels = DynamicChannels(), dynMessage: [UInt8] = [], graphics: Graphics?, graphicsAt = 0, displayAt: Int?, mostPixels = 0
    /// What the pane wants, and what the far desktop has or was last asked for; `tries` = asked for this same size.
    private var sizeWanted = (w: 0, h: 0, scale: 0), tries = 0, reached = false, triedAt = -1e9
    private lazy var sizeThere = (w: cfg.width, h: cfg.height, scale: cfg.scale)
    /// The pipeline sent something this decoder cannot follow: connecting again without it is worth a try.
    public private(set) var graphicsFailed = false
    private func dynSend(_ m: [UInt8]) { var c = Out(); c.le32(m.count); c.le32(3); send(c.b + m, on: dyn) }
    private func dynamicChunk(_ d: inout In) throws {
        let total = try d.le32(), flags = try d.le32(); guard total <= 1 << 16 else { throw RDPError("channel: length") }
        if flags & 3 == 3 { return try dynamic(&d) }
        if flags & 1 != 0 { dynMessage = [] }
        guard dynMessage.count + d.left <= total else { throw RDPError("channel: length") }
        dynMessage += try d.take(d.left); if flags & 2 != 0 { var m = In(dynMessage); dynMessage = []; try dynamic(&m) }
    }
    private func dynamic(_ d: inout In) throws {
        guard let e = try channels.receive(&d, takes: { $0 == DynamicChannels.display || $0 == DynamicChannels.graphics && cfg.graphics }, send: dynSend) else { return }
        switch e {
        case .opened(let id, DynamicChannels.graphics):
            let g = Graphics(); graphics = g; graphicsAt = id; g.stop = { [weak self] in self?.shouldStop?() == true }
            g.onReset = { [weak self] w, h in self?.resize(w, h); self?.sizeCame() }
            g.onPresent = { [weak self] s, d, x, y in self?.present(s, d, x, y) }
            g.onFrame = { [weak self] in self?.finish() }
        case .opened(let id, _): displayAt = id
        // A new one may be open before the old one goes.
        case .closed(let id, _): if id == graphicsAt { graphics = nil }; if id == displayAt { displayAt = nil; mostPixels = 0; sizeThere = (fb.width, fb.height, sizeThere.scale) }
        case .message(let id, DynamicChannels.graphics, let m): if id == graphicsAt { do { try graphics?.receive(m) } catch { graphicsFailed = true; throw error } }
        case .message(let id, _, var m):
            if id == displayAt, try m.le32() == 5 { try m.skip(4); let n = try m.le32(), a = try m.le32(), b = try m.le32(); mostPixels = min(1 << 40, max(1, n)) &* min(a, 1 << 16) &* min(b, 1 << 16); askSize() }
        }
        if let g = graphics { for m in g.takeOutput() { for p in DynamicChannels.pack(graphicsAt, m) { dynSend(p) } }; if !g.codecs.isEmpty { codecs = g.codecs } }
    }
    private func present(_ s: Framebuffer, _ d: Dirty, _ x: Int, _ y: Int) {
        lock.lock(); defer { lock.unlock() }
        for r in d.rects {
            guard x < fb.width, y < fb.height else { return }
            let w = min(r.w, fb.width - x - r.x), h = min(r.h, fb.height - y - r.y); guard w > 0, h > 0 else { continue }
            for j in 0..<h { memcpy(fb.px + (y + r.y + j) * fb.width + x + r.x, s.px + (r.y + j) * s.width + r.x, w * 4) }
            partial.add(Rect(x + r.x, y + r.y, w, h))
        }
    }
    /// The pane has another size now: the far desktop follows, where it can (Windows 8.1 and later).
    public func resize(width: Int, height: Int, scale: Int) {
        let w = (w: max(200, min(8192, width)) & ~1, h: max(200, min(8192, height)), scale: scale)
        if w != sizeWanted { sizeWanted = w; tries = 0; reached = false }                // a tab shown again wants nothing new
        askSize()
    }
    /// The far end has set a size of its own accord or ours: asked again if it is not the pane's, twice at most
    /// unless it did follow once and some time has passed.
    private func sizeCame() { sizeThere = (fb.width, fb.height, sizeThere.scale); if (fb.width, fb.height) == (sizeWanted.w, sizeWanted.h) { reached = true }; askSize() }
    private func askSize() {
        let w = sizeWanted; guard let id = displayAt, mostPixels > 0, w.w > 0, w.w * w.h <= mostPixels, w != sizeThere else { return }
        if reached, clock() - triedAt >= 5 { tries = 0; reached = false }
        guard tries < 2 else { return }
        sizeThere = w; tries += 1; triedAt = clock(); var o = Out(); o.le32(2); o.le32(56); o.le32(40); o.le32(1)
        for v in [1, 0, 0, w.w, w.h, 0, 0, 0, w.scale, w.scale >= 180 ? 180 : w.scale >= 140 ? 140 : 100] { o.le32(v) }
        for p in DynamicChannels.pack(id, o.b) { dynSend(p) }
    }

    // MARK: clipboard (MS-RDPECLIP), text only
    // Nothing of the Mac's clipboard is announced until the user pastes; what the far end copies is fetched at once.
    private var clip = 0, clipReady = false, offered: String?, afterOffer: (() -> Void)?, chunk: [UInt8] = [], asked = 0, askedAt = 0.0, wanted = false, tooLong = false
    var clock: () -> Double = { ProcessInfo.processInfo.systemUptime }
    private(set) var longNames = false
    /// Every piece carries CHANNEL_FLAG_SHOW_PROTOCOL (0x10): the program at the other end reads the header itself, and
    /// Windows drops all of it without a word when the flag is missing (6.2 (21)).
    private func clipSend(_ type: Int, _ flags: Int, _ body: [UInt8]) {
        trace?("clipboard -> \(type) flags \(flags), \(body.count) bytes")
        var o = Out(); o.le16(type); o.le16(flags); o.le32(body.count); let m = o.b + body
        // A new offer, or a word on one, must not wait for all that was asked for before it, nor data for the pieces of a file.
        // Answers to data requests keep their order: nothing else tells which request they belong to.
        let rank = { (m: [UInt8]) in m[0] == 9 ? 2 : m[0] == 5 ? 1 : 0 }
        if let i = bulk.indices.first(where: { ($0 > 0 || bulkAt == 0) && rank(bulk[$0]) > rank(m) }) { bulk.insert(m, at: i) } else { bulk.append(m) }
        if bulk.count == 1, m.count <= 1 << 16 { topUp() }
    }
    /// Messages of the clipboard still to go, and how far the first one is. A long one leaves in portions, each when the
    /// link has got rid of the last: keys and mouse go in between, not behind megabytes of a file.
    private var bulk: [[UInt8]] = [], bulkAt = 0
    public var hasMore: Bool { !bulk.isEmpty }
    public var offerWaits: Bool { bulk.contains { $0[0] == 2 } }
    public func topUp() {
        var room = 1 << 16
        while room > 0, let m = bulk.first {
            let i = bulkAt, e = min(i + 1600, m.count); var c = Out(); c.le32(m.count); c.le32((i == 0 ? 1 : 0) | (e == m.count ? 2 : 0) | 0x10)
            send(c.b + m[i..<e], on: clip); bulkAt = e; room -= 1600
            if e == m.count { bulk.removeFirst(); bulkAt = 0 }
        }
        if bulk.isEmpty { readNext() }
    }

    // MARK: files (MS-RDPECLIP 1.3.2.2.3): a list with the paste, then piece by piece what the far end asks for
    /// Our number for "FileGroupDescriptorW".
    static let fileFormat = 0xC0BC, mostRead = 16 << 20
    private var files: FileOffer?, latest: FileOffer?, kept: [Int: FileOffer] = [:], reads: [FileRead] = [], reading: Int?, readCount = 0, farCan = 0, lastRead = -1e9, begun = false, finished = Set<Int>()
    /// Read it elsewhere and come back with `answer`; the next one is asked for after that.
    public var onRead: ((FileRead) -> Void)?
    public var takesFiles: Bool { ready && clipReady && longNames && farCan & 4 != 0 && onRead != nil }
    private func readNext() {
        guard reading == nil, bulk.isEmpty, !reads.isEmpty, let onRead else { return }
        var r = reads.removeFirst(); readCount += 1; r.number = readCount; reading = readCount; onRead(r)
    }
    /// Only the read that is waited for counts: one given up as failed may still come back.
    public func answer(_ r: FileRead, _ data: [UInt8]?) { guard reading == r.number else { return }; reading = nil; fileAnswer(r.stream, data); readNext() }
    private func fileAnswer(_ stream: Int, _ data: [UInt8]?) { var o = Out(); o.le32(stream); o.raw(data ?? []); clipSend(9, data == nil ? 2 : 1, o.b) }
    private func fileRequest(_ d: inout In) throws {
        let stream = try d.le32(), index = try d.le32(), what = try d.le32(), low = try d.le32(), high = try d.le32(), count = try d.le32(); lastRead = clock()
        guard let f = d.left >= 4 ? kept[try d.le32()] : files, index < f.items.count, !f.items[index].folder else { return fileAnswer(stream, nil) }
        let size = f.items[index].size
        if what == 1 { var o = Out(); o.le32(size); o.le32(size >> 32); return fileAnswer(stream, o.b) }
        guard what == 2, high < 1 << 30, reads.count < 256 else { return fileAnswer(stream, nil) }
        let at = high << 32 | low; begun = true; if count >= size - at { finished.insert(index) } else { finished.remove(index) }; reads.append(FileRead(offer: f, stream: stream, index: index, offset: at, count: max(0, min(count, size - at, Self.mostRead)))); readNext()
    }
    public func offerFiles(_ f: FileOffer, text: String?, then: @escaping () -> Void) -> Bool {
        // Clipboard switched off over there: the paste is its own affair, as with text. No files, but text: the names, as before.
        guard ready, clipReady else { then(); return true }
        guard takesFiles else { return text.map { offerClipboard($0, then: then) } ?? false }
        // A far end that does not lock what it copies would read the rest of the last file out of this one.
        // Half done, it may wait for an answer over there ("overwrite?"), in a file or between two.
        let half = begun && latest?.items.indices.contains { latest!.items[$0].size > 0 && !finished.contains($0) } == true
        if farCan & 0x10 == 0, let last = latest, last.items != f.items, reading != nil || !reads.isEmpty || clock() - lastRead < (half ? 60 : 5) { return false }
        guard farCan & 0x20 != 0 || f.items.allSatisfy({ $0.size <= 0xFFFF_FFFF }) else { return false }
        announce(text.flatMap { $0.utf16.count < maxText ? $0 : nil }, f, then); if latest?.items != f.items { begun = false; finished = [] }; latest = f; return true
    }
    private func clipboardChunk(_ d: inout In) throws {
        let total = try d.le32(), flags = try d.le32()
        if flags & 1 != 0 { chunk = []; tooLong = total > maxText * 2 + 4096 }
        // More text than we take: let it pass by, the session is worth more than the clipboard.
        if tooLong { if flags & 2 != 0 { tooLong = false; asked = max(0, asked - 1) }; return }
        guard total <= maxText * 2 + 4096, chunk.count + d.left <= total else { chunk = []; throw RDPError("clipboard: length") }
        chunk += try d.take(d.left)
        if flags & 2 != 0 { let m = chunk; chunk = []; try clipboard(m) }
    }
    private func clipboard(_ m: [UInt8]) throws {
        var d = In(m); let type = try d.le16(), flags = try d.le16(); d = try { var d = d; return try d.sub(try d.le32()) }()
        guard bulk.count < 4096 else { throw RDPError("clipboard: too many questions") }
        trace?("clipboard <- \(type) flags \(flags), \(d.left) bytes, acted \(acted)")
        switch type {
        case 7:                                                             // capabilities
            let n = try d.le16(); try d.skip(2)
            for _ in 0..<n { let t = try d.le16(); var c = try d.sub(try d.le16() - 4); if t == 1 { try c.skip(4); farCan = try c.le32(); longNames = farCan & 2 != 0 } }
        case 1:                                                             // monitor ready: we have nothing to offer yet
            files = nil; latest = nil; kept = [:]; reads = []; reading = nil
            // Long names, files as streams, without their paths here, kept while they are copied, larger than 4 GB.
            var c = Out(); c.le16(1); c.le16(0); c.le16(1); c.le16(12); c.le32(2); c.le32(0x3E); clipSend(7, 0, c.b); clipSend(2, 0, []); clipReady = true; acted = false; holdsOurText = false
        case 2:                                                             // the far end copied something
            var text = false
            while d.left >= 4 {
                if try d.le32() == 13 { text = true }
                if longNames { while try d.le16() != 0 {} } else { try d.skip(32) }
            }
            clipSend(3, 1, []); fromThere = nil; holdsOurText = false; offered = nil; files = nil; wanted = acted && text && onClipboard != nil
            if acted { onCopied?() }; if wanted {
                // An answer that has not come in 10 s never will; waiting for it would shut out every later copy.
                if clock() - askedAt > 10, chunk.isEmpty, !tooLong { asked = 0 }
                if asked == 0 { askedAt = clock() }                    // the oldest one still out; copies in between do not restart it
                asked += 1; clipSend(4, 0, [13, 0, 0, 0])
            }
        case 3:
            if offerWaits { return }                                      // about an earlier offer: the new one has not even left
            guard flags & 2 != 0, afterOffer != nil else { offerAgain = nil; stopHolding(); return }
            // Refused: another program over there holds the clipboard. Once more, then the chord is dropped, or it would paste what is there.
            if let list = offerAgain { offerAgain = nil; clipSend(2, 0, list) } else { afterOffer = nil; offered = nil; files = nil; holdsOurText = false; onPasteRefused?() }
        case 4:
            let f = try d.le32()
            // One answer at a time: small questions must not pile up large answers.
            let free = out.count < 1 << 16 && !bulk.contains { $0[0] == 5 && $0[2] == 1 }
            if f == 13, let t = offered, free { clipSend(5, 1, utf16(t) + [0, 0]) }
            else if f == Self.fileFormat, let files, free { clipSend(5, 1, files.list) } else { clipSend(5, 2, []) }
        case 5:
            asked = max(0, asked - 1); guard wanted, asked == 0 else { return }; wanted = false     // only the newest copy's answer
            guard flags & 1 != 0 else { return }
            var u: [UInt16] = []; while d.left >= 2 { let v = try d.le16(); if v == 0 { break }; u.append(UInt16(v)) }
            let s = String(decoding: u, as: UTF16.self).replacingOccurrences(of: "\r\n", with: "\n"); fromThere = s; onClipboard?(s)
        case 8: try fileRequest(&d)
        case 10: let id = try d.le32(); if let files {
            // Never given back? The oldest goes, or no later paste would work.
            if kept.count >= 16, kept[id] == nil, let old = kept.keys.min() { kept[old] = nil }; kept[id] = files }
        case 11: kept[try d.le32()] = nil
        default: break
        }
    }
    private var fromThere: String?, offerAgain: [UInt8]?
    public private(set) var holdsOurText = false
    /// The far end would not take the text: nothing was pasted.
    public var onPasteRefused: (() -> Void)?
    public func offerClipboard(_ s: String, then: @escaping () -> Void) -> Bool {
        // No clipboard channel (switched off over there), or its own text: the paste is the far end's own affair.
        guard clipReady, ready, s != fromThere else { then(); return true }
        guard s.utf16.count < maxText else { return false }
        announce(s, nil, then); return true
    }
    private func announce(_ s: String?, _ f: FileOffer?, _ then: @escaping () -> Void) {
        fromThere = nil; wanted = false                            // an answer still on its way is older than this
        offered = s?.plainLines.replacingOccurrences(of: "\n", with: "\r\n"); files = f
        if let f = afterOffer { afterOffer = nil; f() }
        afterOffer = then
        var o = Out(); if f != nil { o.le32(Self.fileFormat); o.raw(utf16("FileGroupDescriptorW") + [0, 0]) }
        if s != nil { o.le32(13); o.zero(longNames ? 2 : 32) }
        offerAgain = o.b; holdsOurText = true; clipSend(2, 0, o.b)
    }

    public var holdsTyping: Bool { afterOffer != nil }
    public func stopHolding() { let f = afterOffer; afterOffer = nil; f?() }

    /// A key or a click went there since its clipboard came up: what it announces before that is what it held already,
    /// not something the user copied.
    private var acted = false

    // MARK: input
    private func input(_ e: [[UInt8]]) {
        guard ready, !e.isEmpty else { return }
        if actedAt == nil { actedAt = clock() }
        if e.count > 15 { input(Array(e[..<15])); return input(Array(e[15...])) }   // the count has four bits
        let body = e.flatMap { $0 }, n = body.count + 3; out += [UInt8(e.count << 2), UInt8(0x80 | n >> 8), UInt8(n & 255)] + body
    }
    public func key(_ k: RemoteKey, down: Bool) { acted = true; input([[UInt8((down ? 0 : 1) | (k.scancode & 0x80 != 0 ? 2 : 0)), UInt8(k.scancode & 0x7F)]]) }
    /// Text typed on the Mac's own layout (Thai included), one UTF-16 unit at a time.
    public func text(_ s: String) { for u in s.utf16 { input([[0x80, UInt8(u & 255), UInt8(u >> 8)], [0x81, UInt8(u & 255), UInt8(u >> 8)]]) } }
    public func unit(_ u: UInt16, down: Bool) { input([[down ? 0x80 : 0x81, UInt8(u & 255), UInt8(u >> 8)]]) }
    public func pointer(x: Int, y: Int, buttons b: UInt8) {
        func e(_ f: Int) -> [UInt8] { var o = Out([0x20]); o.le16(f); o.le16(max(0, min(x, fb.width - 1))); o.le16(max(0, min(y, fb.height - 1))); return o.b }
        var ev = [e(0x800)]; for (bit, f) in [(1, 0x1000), (4, 0x2000), (2, 0x4000)] as [(UInt8, Int)] where (b ^ buttons) & bit != 0 { ev.append(e(f | (b & bit != 0 ? 0x8000 : 0))) }
        if b != 0 { acted = true }; buttons = b; input(ev)
    }
    public func wheel(x: Int, y: Int, dx: Int, dy: Int) {
        func e(_ kind: Int, _ n: Int) -> [UInt8] {
            let v = n; var o = Out([0x20])                 // nine bits, two's complement
            o.le16(kind | (v < 0 ? 0x100 | (v & 0xFF) : v)); o.le16(max(0, min(x, fb.width - 1))); o.le16(max(0, min(y, fb.height - 1))); return o.b
        }
        // An event holds two notches; a fast turn is several of them.
        var ev: [[UInt8]] = []
        for (kind, n) in [(0x200, dy), (0x400, -dx)] { var n = max(-2400, min(2400, n)); while n != 0 { let v = max(-240, min(240, n)); n -= v; ev.append(e(kind, v)) } }
        input(ev)
    }
    /// Hidden tab: Suppress Output, and back with the whole screen.
    /// `suppressed` = the last word the server had, which a reactivation may have come between.
    private var paused = false, suppressed = false, fresh = 0
    public var redrawn: Int? { fresh }
    public func setPaused(_ p: Bool) {
        paused = p; actedAt = nil; lock.lock(); fresh = 0; lock.unlock(); guard ready else { return }; suppressed = p
        if p { shareData(35, [0, 0, 0, 0]) } else { var o = Out([1, 0, 0, 0]); o.le16(0); o.le16(0); o.le16(fb.width - 1); o.le16(fb.height - 1); shareData(35, o.b); refresh() }
    }
    private func refresh() { var o = Out([1, 0, 0, 0]); o.le16(0); o.le16(0); o.le16(fb.width - 1); o.le16(fb.height - 1); shareData(33, o.b) }
}
extension In { func peek16() throws -> Int { var c = self; return try c.le16() } }
