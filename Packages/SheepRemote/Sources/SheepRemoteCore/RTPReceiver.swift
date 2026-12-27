import Foundation

// The picture's packets put together again: RTP (RFC 3550), its payload for HEVC (RFC 7798, with the Mac's own way of writing the
// decoding number), and the reports that go back (RFC 3550, 4585, 5104). sans I/O; the time comes in as seconds of any clock
// that never goes back. Latency first: a hole is given 20 ms to close, then the picture is dropped and a key picture asked for.
// Nothing is given out that refers to something lost, so the decoder never sees a damaged stream.

/// The readable front of an RTP packet.
struct RTPHeader {
    let marker: Bool, type: Int, seq: UInt16, stamp: UInt32, ssrc: UInt32
    /// The header extension's own number and first word. One client reads a picture count out of it; its layout is not proven, so nobody uses it.
    let mark: UInt16?, word: UInt32?
    /// Where the payload lies, without padding.
    let from: Int, to: Int

    /// The size of the front part, or nil when this is no RTP packet or it is cut short.
    static func size(_ p: UnsafeRawBufferPointer) -> Int? {
        guard p.count >= 12, p[0] >> 6 == 2 else { return nil }
        var n = 12 + 4 * Int(p[0] & 15)
        if p[0] & 0x10 != 0 { guard p.count >= n + 4 else { return nil }; n += 4 + 4 * (Int(p[n + 2]) << 8 | Int(p[n + 3])) }
        return p.count >= n ? n : nil
    }
    /// After decryption: the padding is only readable then.
    init?(_ p: UnsafeRawBufferPointer) {
        guard let n = Self.size(p) else { return nil }
        func be32(_ i: Int) -> UInt32 { p.loadUnaligned(fromByteOffset: i, as: UInt32.self).bigEndian }
        marker = p[1] & 0x80 != 0; type = Int(p[1] & 0x7F); seq = UInt16(p[2]) << 8 | UInt16(p[3]); stamp = be32(4); ssrc = be32(8)
        let x = 12 + 4 * Int(p[0] & 15), has = p[0] & 0x10 != 0
        mark = has ? UInt16(p[x]) << 8 | UInt16(p[x + 1]) : nil; word = has && n >= x + 8 ? be32(x + 4) : nil
        var end = p.count; if p[0] & 0x20 != 0 { let pad = Int(p[end - 1]); guard pad > 0, pad < end - n else { return nil }; end -= pad }
        guard end > n else { return nil }; from = n; to = end
    }
}

/// What a decoder takes: one coded picture, which is the whole screen or one of its strips. Give them to ONE decoder, in this order.
public struct VideoUnit: Sendable {
    /// 0 = top.
    public let strip: Int
    /// The last strip of its picture: time to show it.
    public let last: Bool
    public let key: Bool
    /// 24,000 a second. The same in all strips of one picture.
    public let stamp: UInt32
    /// VPS, SPS and PPS units, only with a key picture; `CMVideoFormatDescriptionCreateFromHEVCParameterSets` takes them as they are.
    public let sets: [[UInt8]]
    /// The picture's units, each behind its length in four bytes, as VideoToolbox wants them.
    public let data: [UInt8]
    /// Counts what was given out; `decoderFailed` wants it back.
    public let number: Int
    /// When its first packet came.
    public let arrived: Double
}

/// When to ask for a key picture: at most every 250 ms, and for the same loss again after 700, because an answer can take 620.
struct KeyRequests {
    private(set) var wanted = false
    private var fresh = false, last = -Double.infinity, since = 0.0, number: UInt8 = 0
    /// The last packet of a key picture on its way: that one may be the answer, so it is waited for.
    private var coming = -Double.infinity
    mutating func loss(_ now: Double) { if !wanted { wanted = true; fresh = true; since = now } }
    /// A key picture was hurt itself.
    mutating func hurt(_ now: Double) { loss(now); fresh = true; coming = -.infinity }
    mutating func arriving(_ now: Double) { coming = now }
    mutating func got() { wanted = false; fresh = false; coming = -.infinity }
    /// The request that is due now. The short form first; after a second without a key picture the full one.
    mutating func due(_ now: Double) -> (full: Bool, number: UInt8)? {
        guard wanted, now - coming >= 0.2, now - last >= (fresh ? 0.25 : 0.7) else { return nil }
        last = now; fresh = false; let full = now - since >= 1; if full { number &+= 1 }; return (full, number)
    }
}

/// Puts packets in order, finds what is lost and gives whole pictures out. `strips` is what the offer asked for: with one, a
/// picture leaves with its last packet; with four, the strips of a picture leave top to bottom.
struct RTPReceiver {
    static let wait = 0.02, still = 0.2
    /// Bounds. Everything here holds only packets whose tag was right, but a Mac can be broken or hostile too.
    static let packet = 2048, held = 256, unitBytes = 4 << 20, setBytes = 4096, setCount = 16, units = 64, sources = 8, pictures = 8, queued = 16 << 20

    /// Does every payload carry the 16-bit decoding number? With four strips it does; with one it is said not to, unproven, so the first
    /// packet with parameter sets decides: it parses only one way.
    enum Numbers { case yes, no, unknown(Bool) }

    private struct Held { let place: UInt64, at: Double, marker: Bool, stamp: UInt32, bytes: [UInt8] }
    /// A picture of one source being put together.
    private struct Unit {
        var stamp: UInt32, after: Bool, at: Double, last: Double
        var data: [UInt8] = [], sets: [[UInt8]] = [], key = false, coded = false, bad = false, count = 0, start = 0, piece: Int?
    }
    private struct Source {
        let ssrc: UInt32; var next: UInt64, waiting: [Held] = [], unit: Unit?
        /// Something is missing in front of what comes next.
        var hole = false, asked = false
        /// The newest picture of which this source has begun or ended something.
        var begun: UInt32?, ended: UInt32?, heard = 0.0
        // For the reports
        let first: UInt64; var top: UInt64, got = 0, before = (due: 0, got: 0), jitter = 0.0, transit: Double?, moved = false
        // The Mac's own count of packets, less our highest number: always the same, and more by what was lost at the end.
        var ahead: UInt32?, report: (at: Double, ahead: UInt32)?, told: UInt32?, clock: (mid: UInt32, at: Double)?
        init(_ s: UInt32, _ place: UInt64) { ssrc = s; next = place; first = place; top = place }
    }
    private struct Picture { let stamp: UInt32; let first: Double; var last: Double, units: [(ssrc: UInt32, unit: Unit)] = [] }

    let strips: Int, clock: Double
    private(set) var numbers: Numbers
    private var all: [Source] = [], queue: [Picture] = [], done: UInt32?, strip = 0
    /// The source of the first strip, known from the first key picture.
    private(set) var base: UInt32?
    private var broken = true, keyStamp: UInt32?, keyNumber = 0, given = 0, began: Double?, held: [[UInt8]] = []
    var requests = KeyRequests()
    private(set) var pictures = 0, lost = 0, late = 0, keys = 0

    /// `strips` 0 = only count, for a flow that is reported on and not played.
    init(strips: Int, clock: Double, numbers: Numbers? = nil) { self.strips = strips; self.clock = clock; self.numbers = numbers ?? .unknown(strips != 1) }

    private static func after(_ a: UInt32, _ b: UInt32) -> Bool { Int32(bitPattern: a &- b) > 0 }

    // MARK: Packets in order

    /// One checked and decrypted packet; `place` is its 48-bit number from SRTP.
    mutating func take(_ p: UnsafeRawBufferPointer, place: UInt64, now: Double, into out: inout [VideoUnit]) {
        guard p.count <= Self.packet, let h = RTPHeader(p) else { return }
        guard let i = source(h.ssrc, place, now) else { return }
        note(i, h, place, now); guard strips > 0 else { return }
        if began == nil { began = now }
        if strips > 1 { touch(h.stamp, now) }
        let load = UnsafeRawBufferPointer(rebasing: p[h.from..<h.to])
        if place == all[i].next { all[i].next += 1; read(i, h.marker, h.stamp, load, now, &out); if !all[i].waiting.isEmpty { drain(i, now, &out) } }
        else if place < all[i].next { late += 1 }
        else {
            var at = all[i].waiting.count; while at > 0, all[i].waiting[at - 1].place > place { at -= 1 }
            if at > 0, all[i].waiting[at - 1].place == place { return }
            all[i].waiting.insert(Held(place: place, at: now, marker: h.marker, stamp: h.stamp, bytes: Array(load)), at: at); drain(i, now, &out)
        }
        if strips > 1 { pump(now, &out) }
    }

    private mutating func source(_ ssrc: UInt32, _ place: UInt64, _ now: Double) -> Int? {
        if let i = all.firstIndex(where: { $0.ssrc == ssrc }) { return i }
        let s = Source(ssrc, place)
        if all.count < Self.sources { all.append(s); return all.count - 1 }
        guard let quiet = all.indices.min(by: { all[$0].heard < all[$1].heard }), now - all[quiet].heard > Self.still else { return nil }
        all[quiet] = s; return quiet
    }

    private mutating func note(_ i: Int, _ h: RTPHeader, _ place: UInt64, _ now: Double) {
        let next = place == all[i].top + 1
        all[i].got += 1; all[i].heard = now; all[i].moved = true
        if place > all[i].top { all[i].top = place }
        let t = now * clock - Double(h.stamp)
        // A step of the time stamp past its end, or a pause, is no jitter.
        if let was = all[i].transit { let d = abs(t - was); if d < clock { all[i].jitter += (d - all[i].jitter) / 16 } }
        all[i].transit = t
        // Behind a loss told by a report alone: the very next number says that nothing was missing.
        if let told = all[i].told { if next { all[i].ahead = told }; all[i].told = nil }
        all[i].report = nil
    }

    /// Goes on while the next packet is here; a hole that is too old, or has too much behind it, is given up.
    private mutating func drain(_ i: Int, _ now: Double, _ out: inout [VideoUnit]) {
        var n = 0; let w = all[i].waiting; all[i].waiting = []
        while n < w.count, w[n].place == all[i].next || now - w[n].at >= Self.wait || w.count - n > Self.held {
            let h = w[n]; if h.place != all[i].next { gap(i, now, next: h.stamp) }
            all[i].next = h.place + 1; h.bytes.withUnsafeBytes { read(i, h.marker, h.stamp, $0, h.at, &out) }; n += 1
        }
        all[i].waiting = n == 0 ? w : Array(w[n...])
    }

    /// Packets in front of the next one will not come any more.
    private mutating func gap(_ i: Int, _ now: Double, next: UInt32) {
        lost += 1; all[i].hole = true
        let key = all[i].unit.map { $0.key && !$0.bad } ?? false
        if all[i].unit != nil { all[i].unit!.bad = true; all[i].unit!.data = [] }
        if key { requests.hurt(now); return }
        // A hole of this strip from before the newest key picture is no loss any more; whether it reaches further shows in the pictures.
        if strips > 1, !broken, let k = keyStamp, let e = all[i].ended ?? all[i].begun, Self.after(k, e) { return }
        requests.loss(now)
    }

    // MARK: Payload

    /// A unit's header as a Mac writes it: a known type, layer 0, a level.
    private static func plain(_ a: UInt8, _ b: UInt8) -> Bool { a & 0x81 == 0 && a >> 1 <= 40 && 1...7 ~= b }

    /// The units of an aggregation packet from `at` on, or nil when it does not add up.
    static func split(_ p: UnsafeRawBufferPointer, _ start: Int) -> [Range<Int>]? {
        var at = start, r: [Range<Int>] = []
        while at < p.count {
            guard at + 2 <= p.count else { return nil }; let n = Int(p[at]) << 8 | Int(p[at + 1]); at += 2
            guard n >= 2, at + n <= p.count, r.count < units, p[at] >> 1 & 63 != 48, p[at] >> 1 & 63 != 49 else { return nil }
            r.append(at..<at + n); at += n
        }
        return r.isEmpty ? nil : r
    }

    private mutating func numbered(_ p: UnsafeRawBufferPointer) -> Bool {
        switch numbers {
        case .yes: return true
        case .no: return false
        case .unknown(let guess):
            guard p[0] >> 1 & 63 == 48 else { return guess }
            func fits(_ at: Int) -> Bool { p.count > at && (Self.split(p, at)?.allSatisfy { Self.plain(p[$0.lowerBound], p[$0.lowerBound + 1]) } ?? false) }
            let with = fits(4), without = fits(2); guard with != without else { return guess }
            numbers = with ? .yes : .no; return with
        }
    }

    private mutating func read(_ i: Int, _ marker: Bool, _ stamp: UInt32, _ p: UnsafeRawBufferPointer, _ now: Double, _ out: inout [VideoUnit]) {
        // The next picture begins: the last packet of the one before had no marker.
        if let u = all[i].unit, u.stamp != stamp {
            if !u.coded, !u.bad { all[i].unit!.stamp = stamp } else { end(i, now, &out) }        // parameter sets sent ahead belong to what follows
        }
        if all[i].unit == nil {
            all[i].unit = Unit(stamp: stamp, after: all[i].hole, at: now, last: now); all[i].hole = false; all[i].begun = stamp
            all[i].unit!.data.reserveCapacity(64 << 10)
        }
        // Taken out and put back, so that its bytes are appended to in place.
        var u = all[i].unit!; all[i].unit = nil; u.last = now
        if !u.bad, !piece(&u, p) {
            fault(u, now); u.bad = true; u.data = []; u.sets = []
        }
        if u.key, !u.bad { requests.arriving(now) }
        all[i].begun = stamp; all[i].unit = u
        if marker, u.coded || u.bad { end(i, now, &out) }
    }

    /// One payload into the unit. false = it cannot be read, or the unit lacks its beginning.
    private mutating func piece(_ u: inout Unit, _ p: UnsafeRawBufferPointer) -> Bool {
        guard p.count >= 2 else { return false }; let type = Int(p[0] >> 1 & 63)
        if type >= 50 { return true }                                                    // not for a decoder, and no loss
        let skip = numbered(p) ? 2 : 0
        if type == 48 {
            guard let r = Self.split(p, 2 + skip) else { return false }
            for r in r where !unit(&u, p[r.lowerBound], p[r.lowerBound + 1], UnsafeRawBufferPointer(rebasing: p[(r.lowerBound + 2)..<r.upperBound])) { return false }
            return true
        }
        guard type == 49 else {
            guard p.count > 2 + skip else { return false }
            return unit(&u, p[0], p[1], UnsafeRawBufferPointer(rebasing: p[(2 + skip)...]))
        }
        guard p.count > 3 + skip else { return false }
        let f = p[2], inner = f & 63, first = f & 0x80 != 0, last = f & 0x40 != 0, rest = UnsafeRawBufferPointer(rebasing: p[(3 + skip)...])
        guard inner != 48, inner != 49 else { return false }
        if first {
            guard u.piece == nil, unit(&u, p[0] & 0x81 | inner << 1, p[1], rest) else { return false }
            if !last { u.piece = Int(inner) }
            return true
        }
        guard let open = u.piece, open == Int(inner) else { return false }
        if last { u.piece = nil }
        return add(&u, Int(inner), rest)
    }

    private func add(_ u: inout Unit, _ type: Int, _ body: UnsafeRawBufferPointer) -> Bool {
        if type < 32 {
            guard u.data.count + body.count <= Self.unitBytes else { return false }
            u.data.append(contentsOf: body)
            // The length stands in front of the newest unit.
            let n = u.data.count - u.start - 4; for k in 0..<4 { u.data[u.start + k] = UInt8(truncatingIfNeeded: n >> (24 - 8 * k)) }
        } else if type <= 34, !u.sets.isEmpty {
            guard u.sets[u.sets.count - 1].count + body.count <= Self.setBytes else { return false }
            u.sets[u.sets.count - 1].append(contentsOf: body)
        }
        return true
    }

    /// A new unit with its header; what a decoder does not need (its messages, filler, ends) goes.
    private func unit(_ u: inout Unit, _ a: UInt8, _ b: UInt8, _ body: UnsafeRawBufferPointer) -> Bool {
        guard a & 0x80 == 0, u.piece == nil, u.count < Self.units else { return false }
        let type = Int(a >> 1 & 63); u.count += 1
        if type < 32 {
            // Top bit of the first byte: first part of a picture. Without it in front, the beginning is lost.
            guard let f = body.first, u.coded || f & 0x80 != 0 else { return false }
            if !u.coded { u.coded = true; u.key = 16...23 ~= type }
            u.start = u.data.count; u.data.append(contentsOf: [0, 0, 0, 0, a, b])
        } else if type <= 34 { guard u.sets.count < Self.setCount else { return false }; u.sets.append([a, b]) }
        return add(&u, type, body)
    }

    private mutating func fault(_ u: Unit, _ now: Double) { lost += 1; if u.key { requests.hurt(now) } else { requests.loss(now) } }

    // MARK: Pictures

    private mutating func end(_ i: Int, _ now: Double, _ out: inout [VideoUnit]) {
        guard let u = all[i].unit else { return }
        all[i].unit = nil; all[i].asked = false; all[i].ended = u.stamp
        guard !u.bad, u.coded, u.piece == nil else { if !u.bad { fault(u, now) }; all[i].hole = true; return }
        strips == 1 ? whole(all[i].ssrc, u, now, &out) : place(i, u, now)
    }

    /// The three sets a key picture needs. It may leave out what we have only if nothing in front of it is missing: they could have changed.
    private mutating func sets(_ u: Unit) -> [[UInt8]]? {
        var o: [[UInt8]] = []
        for t in UInt8(32)...34 {
            let own = u.sets.filter { $0[0] >> 1 == t }, use = own.isEmpty && !u.after ? held.filter { $0[0] >> 1 == t } : own
            guard !use.isEmpty else { return nil }; o += use
        }
        held = o; return o
    }

    private mutating func give(_ u: Unit, strip: Int, sets: [[UInt8]], _ out: inout [VideoUnit]) {
        given += 1; if u.key { keyNumber = given; keys += 1 }; if strip == strips - 1 { pictures += 1 }
        out.append(VideoUnit(strip: strip, last: strip == strips - 1, key: u.key, stamp: u.stamp, sets: sets, data: u.data, number: given, arrived: u.at))
    }
    private mutating func fail(_ now: Double) { broken = true; requests.loss(now) }

    /// One strip: the picture leaves at once.
    private mutating func whole(_ ssrc: UInt32, _ u: Unit, _ now: Double, _ out: inout [VideoUnit]) {
        if let base, base != ssrc, !u.key {                              // another source, without the key picture it must begin with
            if let old = all.first(where: { $0.ssrc == base }), now - old.heard < Self.still { return }
            self.base = nil; return fail(now)
        }
        if u.key { guard let s = sets(u) else { return fail(now) }; base = ssrc; broken = false; requests.got(); give(u, strip: 0, sets: s, &out) }
        else if broken || u.after { fail(now) }
        else { requests.got(); give(u, strip: 0, sets: [], &out) }          // nothing is missing, whatever a silence made us think
    }

    /// Is this picture, or one behind it, out or on its way out?
    private func past(_ stamp: UInt32) -> Bool { done.map { !Self.after(stamp, $0) } ?? false || strip > 0 && queue.first.map { Self.after($0.stamp, stamp) } ?? false }

    /// Several strips: the time of a picture's first packet, and of its last, whichever source they are from.
    private mutating func touch(_ stamp: UInt32, _ now: Double) {
        if past(stamp) { return }
        var at = queue.count; while at > 0, Self.after(queue[at - 1].stamp, stamp) { at -= 1 }
        if at > 0, queue[at - 1].stamp == stamp { queue[at - 1].last = now; return }
        queue.insert(Picture(stamp: stamp, first: now, last: now), at: at)
        if queue.count > Self.pictures { queue = []; strip = 0; fail(now) }
    }

    private mutating func place(_ i: Int, _ u: Unit, _ now: Double) {
        let ssrc = all[i].ssrc
        if u.key {
            // Key pictures come from the first strip's source alone; one from elsewhere begins a new group of sources.
            let far = base.map { ssrc &- $0 } ?? UInt32.max
            let silent = base.flatMap { b in all.first { $0.ssrc == b } }.map { now - $0.heard > Self.still } ?? true
            if far != 0, far >= UInt32(strips) || silent { base = ssrc; queue.removeAll { $0.stamp != u.stamp }; strip = 0; done = nil; broken = true }
            else if let d = done, !Self.after(u.stamp, d) { queue = []; strip = 0; done = nil; broken = true }
        }
        if past(u.stamp) {                                               // too late, and no harm if a key picture has gone out since
            late += 1; all[i].hole = true; if let k = keyStamp, !broken, Self.after(k, u.stamp), Double(k &- u.stamp) < clock / 2 { return }; return fail(now)
        }
        touch(u.stamp, now)
        guard let k = queue.firstIndex(where: { $0.stamp == u.stamp }), !queue[k].units.contains(where: { $0.ssrc == ssrc }) else { return fail(now) }
        queue[k].units.append((ssrc, u))
        if queue.reduce(0, { $0 + $1.units.reduce(0) { $0 + $1.unit.data.count } }) > Self.queued { queue = []; strip = 0; fail(now) }
    }

    /// Will the missing strip of the first picture never come?
    private func over(_ p: Picture, _ now: Double) -> Bool {
        if let base, let s = all.first(where: { $0.ssrc == base &+ UInt32(strip) }) {
            if let b = s.begun, Self.after(b, p.stamp) { return true }
            if let e = s.ended, !Self.after(p.stamp, e) { return true }
        }
        return queue.count > 1 && now - queue[1].first >= Self.wait || now - p.last >= Self.still || now - p.first >= 2
    }

    private mutating func pump(_ now: Double, _ out: inout [VideoUnit]) {
        func drop() { done = queue[0].stamp; queue.removeFirst(); strip = 0 }
        while let p = queue.first {
            let u = base.flatMap { b in p.units.first { $0.ssrc == b &+ UInt32(strip) } }?.unit
            // Stuck, and a later key picture is here: it needs nothing of what is before it.
            if broken || u == nil, let b = base, let k = queue.lastIndex(where: { $0.units.contains { $0.ssrc == b && $0.unit.key } }), k > 0 { done = queue[k - 1].stamp; queue.removeFirst(k); strip = 0; broken = true; continue }
            guard let u else { if over(p, now) { drop(); fail(now); continue }; return }
            var s: [[UInt8]] = []
            if u.key, strip == 0 {
                guard let own = sets(u) else { drop(); fail(now); continue }
                s = own; broken = false; keyStamp = p.stamp; requests.got()
            } else if broken || u.after && p.stamp != keyStamp { drop(); fail(now); continue }
            give(u, strip: strip, sets: s, &out); strip += 1
            if strip == strips { drop() }
        }
    }

    /// Bytes held at the moment, for the tests' bounds.
    var stored: Int {
        func size(_ u: Unit) -> Int { u.data.count + u.sets.reduce(0) { $0 + $1.count } }
        return all.reduce(0) { $0 + $1.waiting.reduce(0) { $0 + $1.bytes.count } + ($1.unit.map(size) ?? 0) } + queue.reduce(0) { $0 + $1.units.reduce(0) { $0 + size($1.unit) } }
    }

    // MARK: Time

    /// Holes and silences grow old without a packet. Call it every `pause` seconds.
    mutating func tick(_ now: Double, into out: inout [VideoUnit]) {
        guard strips > 0 else { return }
        for i in all.indices {
            if !all[i].waiting.isEmpty { drain(i, now, &out) }
            if let u = all[i].unit, all[i].waiting.isEmpty {
                let quiet = now - u.last
                if quiet >= 0.05, u.coded, !u.bad, u.piece == nil { end(i, now, &out) }         // whole, but no marker came
                else if quiet >= Self.still, !all[i].asked, strips == 1 { all[i].asked = true; if u.key { requests.hurt(now) } else { requests.loss(now) } }
            }
            // The last picture before a still screen, lost with all its packets: only the Mac's count knows.
            if let r = all[i].report, now - r.at >= Self.still { all[i].report = nil; all[i].told = r.ahead; requests.loss(now) }
        }
        if strips > 1 { pump(now, &out) }
        if keyNumber == 0, let began, now - began >= 0.3 { requests.loss(now) }
    }
    var pause: Double { all.contains { !$0.waiting.isEmpty } || queue.count > 1 ? 0.005 : !queue.isEmpty || requests.wanted || all.contains { $0.unit != nil || $0.report != nil } ? 0.05 : 0.25 }

    /// The decoder could not read the unit with this number. Trouble from before the newest key picture is over already.
    mutating func decoderFailed(_ number: Int, _ now: Double) { if number >= keyNumber { fail(now) } }

    /// Whom to ask for a key picture: the first strip's source, before it is known the lowest that is heard.
    var target: UInt32? {
        guard let newest = all.max(by: { $0.heard < $1.heard }) else { return nil }
        let alive = all.filter { newest.heard - $0.heard < Self.still }       // never one that is gone while others send
        if let base, alive.contains(where: { $0.ssrc == base }) { return base }
        return alive.min { Int32(bitPattern: $0.ssrc &- $1.ssrc) < 0 }?.ssrc
    }

    // MARK: Reports

    mutating func heard(_ r: RTCP.Sender, _ now: Double) {
        guard let i = all.firstIndex(where: { $0.ssrc == r.ssrc }) else { return }
        all[i].clock = (r.middle, now)
        // Its count overtakes packets now and then, so a loss is believed only after a silence; and a smaller difference is the better one.
        let d = r.packets &- UInt32(truncatingIfNeeded: all[i].top); guard let a = all[i].ahead else { all[i].ahead = d; return }
        let more = Int32(bitPattern: d &- a)
        if more < 0 { all[i].ahead = d } else if more > 0, more < 10_000, all[i].told == nil, all[i].report == nil { all[i].report = (now, d) }
    }

    /// A block for every source that was heard since the last time.
    mutating func blocks(_ now: Double) -> [RTCP.Block] {
        var o: [RTCP.Block] = []
        for i in all.indices where all[i].moved {
            let s = all[i], due = Int(min(s.top - min(s.first, s.top), 1 << 40)) + 1, d = due - s.before.due, g = s.got - s.before.got
            all[i].before = (due, s.got); all[i].moved = false
            o.append(RTCP.Block(ssrc: s.ssrc, share: d > 0 && d > g ? min(255, (d - g) * 256 / d) : 0, lost: due - s.got, highest: UInt32(truncatingIfNeeded: s.top), jitter: UInt32(min(s.jitter, 1e9)),
                                sender: s.clock?.mid ?? 0, delay: s.clock.map { UInt32(min(max(0, now - $0.at), 60_000) * 65536) } ?? 0))
        }
        return o
    }
}

/// RTCP: what we say, and the little we read of what the Mac says.
enum RTCP {
    struct Block { var ssrc: UInt32, share = 0, lost = 0, highest: UInt32 = 0, jitter: UInt32 = 0, sender: UInt32 = 0, delay: UInt32 = 0 }
    struct Sender { var ssrc: UInt32, middle: UInt32, stamp: UInt32, packets: UInt32, about: UInt32? }

    private static func words(_ v: UInt32...) -> [UInt8] { v.flatMap { v in (0..<4).map { UInt8(truncatingIfNeeded: v >> (24 - 8 * UInt32($0))) } } }
    private static func packet(_ count: Int, _ type: Int, _ body: [UInt8]) -> [UInt8] { var o = Out(); o.u8(0x80 | count); o.u8(type); o.be16(body.count / 4); return o.b + body }
    static func receiver(from: UInt32, _ blocks: [Block] = []) -> [UInt8] {
        let b = blocks.prefix(31)
        return packet(b.count, 201, words(from) + b.flatMap { k in
            words(k.ssrc, UInt32(k.share) << 24 | UInt32(max(-0x80_0000, min(k.lost, 0x7F_FFFF)) & 0xFF_FFFF), k.highest, k.jitter, k.sender, k.delay) })
    }
    static func name(from: UInt32, _ s: String) -> [UInt8] {
        let n = Array(s.utf8.prefix(255)); var o = words(from) + [1, UInt8(n.count)] + n + [0]; while o.count % 4 != 0 { o.append(0) }
        return packet(1, 202, o)
    }
    /// "A picture is lost" (PLI), and "send a whole one" (FIR), whose number rises with every new request.
    static func pictureLost(from: UInt32, about: UInt32) -> [UInt8] { packet(1, 206, words(from, about)) }
    static func keyPicture(from: UInt32, about: UInt32, number: UInt8) -> [UInt8] { packet(4, 206, words(from, 0, about, UInt32(number) << 24)) }

    /// The sender reports of one datagram; nil when its packets do not add up to it.
    static func senders(_ p: UnsafeRawBufferPointer) -> [Sender]? {
        func be32(_ i: Int) -> UInt32 { p.loadUnaligned(fromByteOffset: i, as: UInt32.self).bigEndian }
        var at = 0, o: [Sender] = []
        while at < p.count {
            guard at + 4 <= p.count, p[at] >> 6 == 2, p[at + 1] >= 192 else { return nil }
            let n = 4 + 4 * (Int(p[at + 2]) << 8 | Int(p[at + 3])), count = Int(p[at] & 31); guard at + n <= p.count else { return nil }
            if p[at + 1] == 200 {
                guard n >= 28 + 24 * count else { return nil }
                o.append(Sender(ssrc: be32(at + 4), middle: be32(at + 10), stamp: be32(at + 16), packets: be32(at + 20), about: count > 0 ? be32(at + 28) : nil))
            }
            at += n
        }
        return o
    }
}

/// One UDP flow of the session, picture or sound: datagrams in; pictures and datagrams out. For one thread.
///
/// Read the socket until it is empty, hand every datagram to `receive`, then call `tick` once and send what it returns; call `tick` again
/// after `pause` seconds at the latest.
public final class MediaFlow {
    private let down: SRTP, up: SRTP, payload: Int, name: String
    private var receiver: RTPReceiver, report = -Double.infinity, first: Double?
    /// Our identifier, the one our proposal named: the Mac listens to no other.
    public private(set) var own: UInt32
    /// Valid packets of any kind stop coming when the network is gone; a still screen only stops the pictures.
    public private(set) var lastHeard: Double?
    /// Valid packets with content; reports are not among them.
    public private(set) var content = 0
    /// Only reports have come: the source they speak of, and since when.
    private var silent: (about: UInt32, since: Double, asked: Double)?

    /// `down`, `up`: the 46-byte keys of this flow. `reports`: with new keys for the same `own`, the `reports` of the flow before.
    /// `strips` 0 = answer with reports only and throw the content away (sound that is off).
    public init(down: [UInt8], up: [UInt8], own: UInt32, payload: Int, strips: Int, clock: Double, reports: UInt32 = 0) throws {
        guard 0...8 ~= strips else { throw RemoteError("strips") }
        self.down = try SRTP(down); self.up = try SRTP(up, reports: reports); self.own = own; self.payload = payload
        name = random(6).map { String($0, radix: 16) }.joined(); receiver = RTPReceiver(strips: strips, clock: clock)
    }
    public static func picture(_ o: MediaOffer, reports: UInt32 = 0) throws -> MediaFlow { try MediaFlow(down: o.pictureDown, up: o.pictureUp, own: o.sources.picture, payload: 100, strips: o.strips, clock: 24_000, reports: reports) }
    public static func sound(_ o: MediaOffer, reports: UInt32 = 0) throws -> MediaFlow { try MediaFlow(down: o.soundDown, up: o.soundUp, own: o.sources.sound, payload: 101, strips: 0, clock: 48_000, reports: reports) }

    public var reports: UInt32 { up.reports }
    /// `dropped`: a wrong tag, a repeat, no packet at all. `lost`: holes given up, not packets.
    public var statistics: (opened: Int, dropped: Int, pictures: Int, keys: Int, lost: Int, late: Int) { (down.opened, down.dropped, receiver.pictures, receiver.keys, receiver.lost, receiver.late) }

    /// Opens the datagram where it lies.
    public func receive(_ d: UnsafeMutableRawBufferPointer, now: Double) -> [VideoUnit] {
        guard d.count >= 12, d.count <= RTPReceiver.packet else { return [] }
        if 200...207 ~= d[1] {
            guard let n = down.openReport(d), let all = RTCP.senders(UnsafeRawBufferPointer(rebasing: d[..<n])) else { return [] }
            lastHeard = now
            for r in all { if let a = r.about, a != 0 { own = a }; receiver.heard(r, now) }
            if first == nil, receiver.strips > 0, let r = all.first { silent = (r.ssrc, silent?.since ?? now, silent?.asked ?? -.infinity) }
            return []
        }
        guard Int(d[1] & 0x7F) == payload, let p = down.open(d) else { return [] }
        lastHeard = now; content += 1; if first == nil { first = now; silent = nil }
        var out: [VideoUnit] = []; receiver.take(UnsafeRawBufferPointer(rebasing: d[..<p.count]), place: p.place, now: now, into: &out); return out
    }

    /// A report every second from the first packet on, and requests for a key picture when one is due.
    public func tick(now: Double) -> (units: [VideoUnit], send: [[UInt8]]) {
        var out: [VideoUnit] = []; receiver.tick(now, into: &out)
        guard first != nil else {
            // Everything so far was lost, and a still screen sends nothing more by itself.
            guard let s = silent, now - s.since >= 0.5, now - s.asked >= 0.7 else { return (out, []) }
            silent!.asked = now
            return (out, up.sealReport(RTCP.receiver(from: own) + RTCP.name(from: own, name) + RTCP.pictureLost(from: own, about: s.about)).map { [$0] } ?? [])
        }
        var ask: [UInt8] = []
        if let about = receiver.target, let r = receiver.requests.due(now) { ask = r.full ? RTCP.keyPicture(from: own, about: about, number: r.number) : RTCP.pictureLost(from: own, about: about) }
        guard !ask.isEmpty || now - report >= 1 else { return (out, []) }
        report = now
        return (out, up.sealReport(RTCP.receiver(from: own, receiver.blocks(now)) + RTCP.name(from: own, name) + ask).map { [$0] } ?? [])
    }
    public var pause: Double { receiver.pause }
    /// The picture has a hole that only a key picture mends.
    public var needsKey: Bool { receiver.requests.wanted }

    /// To open a way through a router when nothing has come yet: an empty report, protected like the others.
    public func knock() -> [UInt8]? { up.sealReport(RTCP.receiver(from: own)) }

    /// The decoder refused the unit with this number: nothing more is given out before the next key picture.
    public func decoderFailed(_ number: Int, now: Double) { receiver.decoderFailed(number, now) }
}
