import XCTest
import AppKit
@testable import SheepRemoteCore
@testable import SheepRemote

/// Files and folders pasted from this Mac (MS-RDPECLIP), the server side played by hand.
final class FilesTests: XCTestCase {
    typealias Message = (type: Int, flags: Int, body: [UInt8])
    let t = RemoteTests()
    func le(_ v: Int...) -> [UInt8] { v.flatMap { v in (0..<4).map { UInt8(truncatingIfNeeded: v >> ($0 * 8)) } } }
    func int(_ b: [UInt8], _ at: Int) -> Int { (0..<4).reduce(0) { $0 | Int(b[at + $1]) << ($1 * 8) } }
    /// Everything the client has to say, put together again from its pieces.
    func said(_ c: RDPClient) -> [Message] {
        var o = c.takeOutput(), n = 0; while c.hasMore, n < 10_000 { c.topUp(); o += c.takeOutput(); n += 1 }
        return Self.messages(&o)
    }
    static func messages(_ o: inout [UInt8]) -> [Message] {
        var at = 0, m: [UInt8] = [], r: [Message] = [], done = 0
        while at + 4 <= o.count, o[at] == 3 {
            let n = Int(o[at + 2]) << 8 | Int(o[at + 3]); guard at + n <= o.count else { break }
            if n > 23, o[at + 10] == 3, o[at + 11] == 0xEC {
                let f = o[at + 19]; XCTAssertEqual(f & 0x10, 0x10); if f & 1 != 0 { m = [] }; m += o[(at + 23)..<(at + n)]
                if f & 2 != 0 { r.append((Int(m[0]), Int(m[2]), Array(m[8...]))); done = at + n }
            } else { done = max(done, at + n) }
            at += n
        }
        if done == at { o.removeFirst(at) }                                 // a message not whole yet is read again with the rest
        else { o.removeFirst(done) }
        return r
    }
    static let can: [UInt8] = [1, 0, 0, 0, 1, 0, 12, 0, 2, 0, 0, 0, 0x3E, 0, 0, 0]
    func up(_ flags: UInt8 = 0x3E, reads: Bool = true) throws -> RDPClient {
        let c = try t.session(); if reads { c.onRead = { [unowned c] r in c.answer(r, r.load()) } }
        var b = Self.can; b[12] = flags; try t.clip(c, 7, 0, b); try t.clip(c, 1, 0, []); _ = said(c); return c
    }
    func offer(_ s: String, _ name: String = "a.txt") -> FileOffer {
        let b = Array(s.utf8); return FileOffer([.init(name: name, size: b.count, folder: false, written: 0)]) { _, at, n in Array(b[at..<(at + n)]) }!
    }
    func ask(_ c: RDPClient, _ stream: Int, _ index: Int, _ at: Int, _ n: Int, lock: Int? = nil) throws -> Message {
        try t.clip(c, 8, 0, le(stream, index, 2, at, at >> 32, n) + (lock.map { le($0) } ?? [])); return try XCTUnwrap(said(c).last)
    }
    func temp() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("sheep-files-\(UUID().uuidString)"); try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: d) }; return d
    }

    func testAPasteOfFiles() throws {
        let c = try t.session(); c.onRead = { [unowned c] r in c.answer(r, r.load()) }; try t.clip(c, 7, 0, Self.can); try t.clip(c, 1, 0, [])
        var o = said(c); XCTAssertEqual(o.map(\.type), [7, 2]); XCTAssertEqual(o[0].body, Self.can, "streams, no paths, locks, larger than 4 GB")
        var pasted = 0; XCTAssertTrue(c.offerFiles(offer("hello"), text: "a.txt") { pasted += 1 })
        o = said(c); XCTAssertEqual(o.map(\.type), [2]); XCTAssertEqual(o[0].body, le(0xC0BC) + utf16("FileGroupDescriptorW") + [0, 0] + le(13) + [0, 0]); XCTAssertEqual(pasted, 0)
        try t.clip(c, 3, 1, []); XCTAssertEqual(pasted, 1)
        try t.clip(c, 4, 0, le(0xC0BC)); o = said(c); XCTAssertEqual(o[0].type, 5); XCTAssertEqual(o[0].flags, 1); let l = o[0].body
        XCTAssertEqual(l.count, 4 + 592); XCTAssertEqual(int(l, 0), 1); XCTAssertEqual(int(l, 4), 0x4064); XCTAssertEqual(int(l, 4 + 36), 0x80)
        XCTAssertEqual(int(l, 4 + 56) | int(l, 4 + 60) << 32, 116_444_736_000_000_000, "1970 counted from 1601"); XCTAssertEqual(int(l, 4 + 64), 0); XCTAssertEqual(int(l, 4 + 68), 5)
        XCTAssertEqual(Array(l[76..<88]), utf16("a.txt") + [0, 0])
        try t.clip(c, 4, 0, le(13)); XCTAssertEqual(said(c)[0].body, utf16("a.txt") + [0, 0])
        try t.clip(c, 8, 0, le(7, 0, 1, 0, 0, 8)); o = said(c); XCTAssertEqual(o[0].type, 9); XCTAssertEqual(o[0].flags, 1); XCTAssertEqual(o[0].body, le(7, 5, 0))
        XCTAssertEqual(try ask(c, 8, 0, 1, 3).body, le(8) + Array("ell".utf8)); XCTAssertEqual(try ask(c, 8, 0, 3, 100).body, le(8) + Array("lo".utf8))
        let end = try ask(c, 9, 0, 5, 100); XCTAssertEqual(end.flags, 1); XCTAssertEqual(end.body, le(9), "the end is no error")
        XCTAssertEqual(try ask(c, 9, 0, 1 << 40, 100).body, le(9))
        for (i, at) in [(1, 0), (0xFFFF_FFFF, 0), (0, 1 << 62)] { let r = try ask(c, 10, i, at, 4); XCTAssertEqual(r.flags, 2); XCTAssertEqual(r.body, le(10)) }
    }
    /// What was copied stays readable for a copy still running, whatever is on the clipboard by then.
    func testLockedFilesOutliveTheNextCopy() throws {
        let c = try up(); XCTAssertTrue(c.offerFiles(offer("first"), text: nil) {}); try t.clip(c, 10, 0, le(1))
        XCTAssertTrue(c.offerFiles(offer("second"), text: nil) {}); try t.clip(c, 10, 0, le(2))
        XCTAssertEqual(try ask(c, 1, 0, 0, 9, lock: 1).body, le(1) + Array("first".utf8)); XCTAssertEqual(try ask(c, 1, 0, 0, 9, lock: 2).body, le(1) + Array("second".utf8))
        XCTAssertTrue(c.offerClipboard("text") {}); XCTAssertEqual(try ask(c, 1, 0, 0, 9, lock: 1).flags, 1); XCTAssertEqual(try ask(c, 1, 0, 0, 9).flags, 2, "no files on offer now")
        try t.clip(c, 11, 0, le(1)); XCTAssertEqual(try ask(c, 1, 0, 0, 9, lock: 1).flags, 2); XCTAssertEqual(try ask(c, 1, 0, 0, 9, lock: 2).flags, 1)
        c.key(.control, down: true); _ = c.takeOutput(); try t.clip(c, 2, 0, []); XCTAssertEqual(try ask(c, 1, 0, 0, 9, lock: 2).flags, 1, "copied over there meanwhile")
        // Locks never given back do not stop the pastes after them.
        for i in 3..<40 { XCTAssertTrue(c.offerFiles(offer("n\(i)"), text: nil) {}); try t.clip(c, 10, 0, le(i)) }
        XCTAssertEqual(try ask(c, 1, 0, 0, 9, lock: 39).body, le(1) + Array("n39".utf8)); XCTAssertEqual(try ask(c, 1, 0, 0, 9, lock: 3).flags, 2)
    }
    /// A far end that names no lock would get the rest of the first file out of the second.
    func testWithoutLocksASecondCopyWaitsForTheFirst() throws {
        let c = try up(0x2E); var now = 100.0; c.clock = { now }; let a = offer("aaaaaaaa", "a"), b = offer("bbbbbbbb", "b")
        XCTAssertTrue(c.offerFiles(a, text: nil) {}); XCTAssertEqual(try ask(c, 1, 0, 0, 4).body, le(1) + Array("aaaa".utf8))
        XCTAssertFalse(c.offerFiles(b, text: nil) {}); XCTAssertEqual(try ask(c, 1, 0, 4, 4).body, le(1) + Array("aaaa".utf8)); XCTAssertTrue(c.offerFiles(a, text: nil) {}, "the same again does no harm")
        now += 4; _ = try ask(c, 1, 0, 0, 4); XCTAssertTrue(c.offerClipboard("text") {}); XCTAssertEqual(try ask(c, 1, 0, 4, 4).flags, 2); now += 40; XCTAssertFalse(c.offerFiles(b, text: nil) {}, "an open question over there: half of a is still to come")
        now += 30; XCTAssertTrue(c.offerFiles(b, text: nil) {}); XCTAssertEqual(try ask(c, 1, 0, 0, 4).body, le(1) + Array("bbbb".utf8))
        let l = try up(); XCTAssertTrue(l.offerFiles(a, text: nil) {}); _ = try ask(l, 1, 0, 0, 4); XCTAssertTrue(l.offerFiles(b, text: nil) {}, "with locks at once")
        let d = try up(0x2E); d.clock = { now }; XCTAssertTrue(d.offerFiles(a, text: nil) {}); _ = try ask(d, 1, 0, 0, 4); _ = try ask(d, 1, 0, 4, 4); XCTAssertFalse(d.offerFiles(b, text: nil) {}); now += 6; XCTAssertTrue(d.offerFiles(b, text: nil) {}, "read to its end")
        let two = FileOffer(["p", "q"].map { .init(name: $0, size: 4, folder: false, written: 0) } + [.init(name: "none", size: 0, folder: false, written: 0)]) { _, _, k in [UInt8](repeating: 65, count: k) }!, e = try up(0x2E); e.clock = { now }
        XCTAssertTrue(e.offerFiles(two, text: nil) {}); now += 6; XCTAssertTrue(e.offerFiles(b, text: nil) {}, "never asked for"); XCTAssertTrue(e.offerFiles(two, text: nil) {}); _ = try ask(e, 1, 0, 0, 4); now += 6; XCTAssertFalse(e.offerFiles(b, text: nil) {}, "between two files")
        _ = try ask(e, 1, 1, 0, 4); now += 6; XCTAssertTrue(e.offerFiles(b, text: nil) {})
    }
    /// Given up as failed, a read may still come back; it must not answer for the next one, and nothing waits for it.
    func testAReadThatNeverReturns() throws {
        let c = try up(reads: false); var r: [FileRead] = []; c.onRead = { r.append($0) }; XCTAssertTrue(c.offerFiles(offer("hello"), text: nil) {}); _ = said(c)
        try t.clip(c, 8, 0, le(1, 0, 2, 0, 0, 5)); try t.clip(c, 8, 0, le(2, 0, 2, 0, 0, 5)); XCTAssertEqual(r.count, 1); c.answer(r[0], nil); var o = said(c); XCTAssertEqual(o.map(\.flags), [2]); XCTAssertEqual(r.count, 2)
        c.answer(r[0], [9]); XCTAssertEqual(said(c).count, 0, "too late"); c.answer(r[1], r[1].load()); o = said(c); XCTAssertEqual(o.map(\.body), [le(2) + Array("hello".utf8)])
        try t.clip(c, 8, 0, le(3, 0, 2, 0, 0, 5)); try t.clip(c, 1, 0, []); XCTAssertTrue(c.offerFiles(offer("x"), text: nil) {}); try t.clip(c, 8, 0, le(4, 0, 2, 0, 0, 5)); XCTAssertEqual(r.count, 4, "a clipboard started again forgets it")
    }
    /// A new offer goes right behind the message on its way, ahead of everything asked for earlier.
    func testAnOfferDoesNotQueueBehindFiles() throws {
        let c = try up(), n = 1 << 20; XCTAssertTrue(c.offerFiles(FileOffer([.init(name: "b", size: n, folder: false, written: 0)]) { _, _, k in [UInt8](repeating: 7, count: k) }!, text: nil) {}); _ = said(c); try t.clip(c, 3, 1, [])
        try t.clip(c, 8, 0, le(1, 0, 2, 0, 0, n)); c.topUp(); var o = c.takeOutput(); try t.clip(c, 4, 0, le(0xC0BC))
        XCTAssertTrue(c.offerClipboard("new") {}); try t.clip(c, 4, 0, le(99)); XCTAssertTrue(c.offerWaits); XCTAssertTrue(c.holdsTyping)
        while c.offerWaits { c.topUp(); o += c.takeOutput() }; while c.hasMore { c.topUp(); o += c.takeOutput() }
        XCTAssertEqual(Self.messages(&o).map { "\($0.type) \($0.flags)" }, ["9 1", "2 0", "5 1", "5 2"], "answers keep the order they were asked in")
        // The word on an earlier paste comes late: this one has not left, so its keys stay.
        var ran = 0; try t.clip(c, 8, 0, le(1, 0, 2, 0, 0, n)); _ = said(c); XCTAssertTrue(c.offerFiles(offer("x"), text: nil) {}); _ = said(c); try t.clip(c, 3, 1, []); try t.clip(c, 8, 0, le(1, 0, 2, 0, 0, 1)); _ = said(c)
        XCTAssertTrue(c.offerFiles(FileOffer([.init(name: "b", size: n, folder: false, written: 0)]) { _, _, k in [UInt8](repeating: 7, count: k) }!, text: nil) {}); _ = said(c); try t.clip(c, 8, 0, le(1, 0, 2, 0, 0, n)); c.topUp(); _ = c.takeOutput()
        XCTAssertTrue(c.offerClipboard("two") { ran += 1 }); XCTAssertTrue(c.offerWaits); try t.clip(c, 3, 1, []); XCTAssertEqual(ran, 0); _ = said(c); try t.clip(c, 3, 1, []); XCTAssertEqual(ran, 1)
    }
    /// What a server hears, in order: `list`, `file`, `key`.
    func scribe(_ got: RemoteTests.Box, _ then: @escaping @Sendable (String, (UInt8, [UInt8]) -> Void) -> Void) -> Int {
        let hello = wireHello()
        return t.server { s in
            func say(_ b: [UInt8]) { _ = b.withUnsafeBytes { write(s, $0.baseAddress!, b.count) } }
            var small = Int32(1 << 16); setsockopt(s, SOL_SOCKET, SO_RCVBUF, &small, 4); say(hello); var o: [UInt8] = [], b = [UInt8](repeating: 0, count: 1 << 16)
            while true {
                let n = read(s, &b, b.count); if n <= 0 { return }; o += b[..<n]; var at = 0
                while at + 4 <= o.count {
                    let k = o[at] == 3 ? Int(o[at + 2]) << 8 | Int(o[at + 3]) : Int(o[at + 1] & 0x7F) << 8 | Int(o[at + 2]); if at + k > o.count { break }
                    var w = o[at] == 3 ? "" : "key"; if o[at] == 3, k > 23, o[at + 11] == 0xEC, o[at + 19] & 1 != 0 { w = ["2": "list", "9": "file"][String(o[at + 23])] ?? "" }
                    at += k; if !w.isEmpty { got.add(w); then(w) { say(self.wire($0, $1)) } }
                }
                o.removeFirst(at)
            }
        }
    }
    func until(_ s: Double = 15, _ ok: () -> Bool) { let t = Date(); while !ok(), Date().timeIntervalSince(t) < s { RunLoop.current.run(until: Date() + 0.005) } }
    func started(_ port: Int) throws -> RemoteLink {
        let link = RemoteLink(host: "127.0.0.1", port: port, engine: try t.session()); link.start(); let can = RemoteTests.Box()
        until { link.run { if ($0 as! RDPClient).takesFiles { can.add("") } }; return !can.all.isEmpty }; return link
    }
    /// The line stands still for longer than a paste waits for an answer: the keys still come after what they paste.
    func testAPasteDuringASlowCopy() throws {
        let got = RemoteTests.Box(), n = 8 << 20, ask = le(1, 0, 2, 0, 0, n), slow = RemoteTests.Box()
        let link = try started(scribe(got) { w, say in if w == "list", got.all.count == 2 { say(3, []); say(8, ask) }; if w == "file" { slow.add(""); usleep(1_800_000) } }); defer { link.stop() }
        let o = FileOffer([.init(name: "a", size: n, folder: false, written: 0)]) { _, _, k in [UInt8](repeating: 1, count: k) }!
        until { got.all == ["list"] }; link.type { _ = ($0 as! RDPClient).offerFiles(o, text: nil) {} }; until { !slow.all.isEmpty }
        link.type { c in _ = c.offerClipboard("new") { c.key(.control, down: true) } }; link.type { $0.key(.shift, down: true) }
        until { got.all.count >= 6 }; XCTAssertEqual(got.all, ["list", "list", "file", "list", "key", "key"])
    }
    /// The walk through a folder takes its time; what is typed after ⌘V stays after it, and one without an end is given up.
    func testKeysWaitForWhatIsPasted() throws {
        let got = RemoteTests.Box(), link = try started(scribe(got) { w, say in if w == "list" { say(3, []) } }); defer { link.stop() }; let o = offer("x"); until { got.all == ["list"] }
        for _ in 0..<20 {
            let n = got.all.count; link.type(after: { usleep(20_000); return o }) { c, r in _ = (c as! RDPClient).offerFiles(r!, text: nil) { c.key(.control, down: true) } }; link.type { $0.key(.shift, down: true) }
            until { got.all.count == n + 3 }; XCTAssertEqual(Array(got.all.dropFirst(n)), ["list", "key", "key"])
        }
        let n = got.all.count; link.run { [unowned link] _ in link.preparePatience = 200 }; let end = RemoteTests.Box(), slow = DispatchSemaphore(value: 0)
        link.type(after: { slow.wait(); return o }) { _, r in end.add(r == nil ? "given up" : "late") }; link.type { $0.key(.shift, down: true) }
        until { got.all.count > n }; XCTAssertEqual(got.all.last, "key"); slow.signal(); until(0.3) { false }; XCTAssertEqual(end.all, ["given up"])
        link.type(after: { o }) { _, r in end.add(r == nil ? "none" : "next") }; until { end.all.count > 1 }; XCTAssertEqual(end.all.last, "next")
    }
    func testADeadDiskIsToldAndTheNextFileComes() throws {
        let got = RemoteTests.Box(), slow = DispatchSemaphore(value: 0), a = le(1, 0, 2, 0, 0, 5), b = le(2, 1, 2, 0, 0, 5), link = try started(scribe(got) { w, say in if w == "list", got.all.count == 2 { say(3, []); say(8, a); say(8, b) } }); defer { link.stop(); slow.signal() }
        let o = FileOffer([.init(name: "a", size: 5, folder: false, written: 0), .init(name: "b", size: 5, folder: false, written: 0)]) { i, _, k in if i == 0 { slow.wait() }; return [UInt8](repeating: 1, count: k) }!
        until { got.all == ["list"] }; link.run { [unowned link] _ in link.readPatience = 200 }; link.type { _ = ($0 as! RDPClient).offerFiles(o, text: nil) {} }
        until(5) { got.all.count == 4 }; XCTAssertEqual(got.all, ["list", "list", "file", "file"])
    }
    func testOnlyWhereTheFarEndTakesThem() throws {
        // Switched off over there: the chord goes, as with text. No files, but text: the names. Neither: refused.
        var ran = 0; let off = try t.session(); XCTAssertTrue(off.offerFiles(offer("x"), text: nil) { ran += 1 }); XCTAssertEqual(ran, 1); XCTAssertEqual(off.takeOutput(), []); XCTAssertFalse(off.holdsOurText)
        let text = try up(2); XCTAssertFalse(text.offerFiles(offer("x"), text: nil) {}); XCTAssertTrue(text.offerFiles(offer("x"), text: "a.txt") {}); XCTAssertEqual(said(text).map(\.body), [le(13) + [0, 0]])
        XCTAssertFalse(try up(reads: false).offerFiles(offer("x"), text: nil) {})
        let big = FileOffer([.init(name: "b", size: 5 << 30, folder: false, written: 0)]) { _, _, n in [UInt8](repeating: 1, count: n) }!
        XCTAssertFalse(try up(0x1E).offerFiles(big, text: nil) {}, "4 GB is the most it can count"); let c = try up(); XCTAssertTrue(c.offerFiles(big, text: nil) {})
        try t.clip(c, 8, 0, le(1, 0, 1, 0, 0, 8)); XCTAssertEqual(said(c).last?.body, le(1, 1 << 30, 1)); XCTAssertEqual(try ask(c, 1, 0, (5 << 30) - 2, 9).body.count, 6)
        XCTAssertEqual(try ask(c, 1, 0, 0, 0xFFFF_FFFF).body.count, 4 + RDPClient.mostRead)
    }
    /// A large answer goes in portions with keys in between; what is asked meanwhile waits and does not pile up.
    func testKeysGoBetweenThePiecesOfAFile() throws {
        let c = try up(); var asked = 0; let n = 1 << 20
        XCTAssertTrue(c.offerFiles(FileOffer([.init(name: "b", size: n, folder: false, written: 0)]) { _, _, k in asked += 1; return [UInt8](repeating: 7, count: k) }!, text: nil) {}); _ = said(c)
        for i in 0..<5 { try t.clip(c, 8, 0, le(i, 0, 2, 0, 0, n)) }
        XCTAssertEqual(asked, 1, "one is read at a time"); XCTAssertTrue(c.hasMore); XCTAssertEqual(c.takeOutput(), [], "a large one waits for the link")
        c.topUp(); var o = c.takeOutput(); XCTAssertLessThan(o.count, 80_000); c.key(.control, down: true); let k = c.takeOutput(); XCTAssertLessThan(k.count, 40); XCTAssertFalse(k.isEmpty)
        while c.hasMore { c.topUp(); o += c.takeOutput() }
        let m = Self.messages(&o); XCTAssertEqual(m.map { int($0.body, 0) }, [0, 1, 2, 3, 4]); XCTAssertTrue(m.allSatisfy { $0.body.count == n + 4 && $0.body[4...].allSatisfy { $0 == 7 } }); XCTAssertEqual(asked, 5)
        // Asked for far more than it reads: refused, then ended; never kept without bound.
        let list = FileOffer((0..<2000).map { .init(name: "f\($0)", size: 1, folder: false, written: 0) }) { _, _, _ in nil }!; XCTAssertTrue(c.offerFiles(list, text: nil) {}); _ = said(c)
        XCTAssertThrowsError(try { for _ in 0..<10_000 { try t.clip(c, 4, 0, le(0xC0BC)); _ = c.takeOutput() } }())
    }
    func testNamesWindowsCanStore() {
        for (a, b) in [("a:b/c?.txt", "a_b_c_.txt"), ("end. .", "end"), ("...", "_"), ("con", "_con"), ("NUL.txt", "_NUL.txt"), ("COM1", "_COM1"), ("COM0", "COM0"), ("console", "console"), ("e\u{301}.txt", "\u{E9}.txt"), ("กำ.txt", "กำ.txt"), (".env", ".env"), ("a\nb", "a_b")] { XCTAssertEqual(Array(FileOffer.windowsName(a).utf16), Array(b.utf16), a) }
    }
    func testGatheringFoldersAndReading() throws {
        let d = try temp(), fm = FileManager.default; func put(_ p: String, _ s: String) throws { let u = d.appendingPathComponent(p); try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true); try Data(s.utf8).write(to: u) }
        try put("one/top.txt", "TOP"); try put("two/top.txt", "OTHER"); try put("dir/b/deep.txt", "deep"); try put("dir/a.txt", ""); try put("dir/.DS_Store", "x"); try put("dir/.env", "e")
        try fm.createDirectory(at: d.appendingPathComponent("dir/empty"), withIntermediateDirectories: true); try fm.createSymbolicLink(atPath: d.path + "/dir/link", withDestinationPath: "/etc"); try fm.createSymbolicLink(atPath: d.path + "/alias", withDestinationPath: d.path + "/one/top.txt")
        let f = try XCTUnwrap(FileOffer.gather(["one/top.txt", "two/top.txt", "dir", "alias"].map { d.path + "/" + $0 }))
        XCTAssertEqual(f.items.map(\.name), ["top.txt", "top (2).txt", "dir", "dir\\.env", "dir\\a.txt", "dir\\b", "dir\\b\\deep.txt", "dir\\empty", "alias"])
        XCTAssertEqual(f.items.map(\.folder), [false, false, true, false, false, true, false, true, false]); XCTAssertEqual(f.items.map(\.size), [3, 5, 0, 1, 0, 0, 4, 0, 3])
        XCTAssertEqual(f.items[0].written, Date().timeIntervalSince1970, accuracy: 60)
        XCTAssertEqual(f.read(0, 0, 3), Array("TOP".utf8)); XCTAssertEqual(f.read(1, 2, 3), Array("HER".utf8)); XCTAssertEqual(f.read(6, 0, 4), Array("deep".utf8)); XCTAssertEqual(f.read(0, 1, 2), Array("OP".utf8))
        let l = f.list; XCTAssertEqual(int(l, 4 + 2 * 592 + 36), 0x10)
        // Cut short or gone since: an error over there, not a file with a hole.
        try Data("T".utf8).write(to: d.appendingPathComponent("one/top.txt")); XCTAssertNil(f.read(0, 0, 3)); try fm.removeItem(at: d.appendingPathComponent("two")); _ = f.read(0, 0, 1); XCTAssertNil(f.read(1, 0, 5))
        // Swapped for something else, written over, or grown at its end since.
        for n in ["a", "b", "c", "log", "s"] { try put("t/" + n, "1111") }; let p = d.path + "/t/", g = try XCTUnwrap(FileOffer.gather(["a", "b", "c", "log"].map { p + $0 }))
        unlink(p + "a"); mkfifo(p + "a", 0o600); XCTAssertNil(g.read(0, 0, 4), "and does not wait"); unlink(p + "b"); symlink(p + "s", p + "b"); XCTAssertNil(g.read(1, 0, 4), "not what was offered")
        XCTAssertNotNil(g.read(2, 0, 2)); try XCTUnwrap(FileHandle(forWritingAtPath: p + "c")).write(Data("2222".utf8)); XCTAssertNil(g.read(2, 2, 2), "half old, half new")
        let h = try XCTUnwrap(FileHandle(forWritingAtPath: p + "log")); try h.seekToEnd(); h.write(Data("more".utf8)); XCTAssertEqual(g.read(3, 0, 2), Array("11".utf8)); h.write(Data("more".utf8)); XCTAssertEqual(g.read(3, 2, 2), Array("11".utf8))
        let x = try XCTUnwrap(FileOffer.gather([p + "s"])); XCTAssertNotNil(x.read(0, 0, 2)); try XCTUnwrap(FileHandle(forWritingAtPath: p + "s")).write(Data("22222222".utf8)); XCTAssertNil(x.read(0, 2, 2), "written anew, and longer")
        // The same before the first piece was asked for: only its old end can tell.
        try put("t/n", String(repeating: "old line\n", count: 100)); let anew = try XCTUnwrap(FileOffer.gather([p + "n"])); try XCTUnwrap(FileHandle(forWritingAtPath: p + "n")).write(Data(String(repeating: "something new\n", count: 100).utf8)); XCTAssertNil(anew.read(0, 0, 900), "cut at its old length it would look whole")
        // One that nobody touched for days is not looked at; growing now, it is an error there and no guess.
        try put("t/q", "1111"); var days = [timeval(tv_sec: Int(Date().timeIntervalSince1970) - 200_000, tv_usec: 0), timeval(tv_sec: Int(Date().timeIntervalSince1970) - 200_000, tv_usec: 0)]; XCTAssertEqual(utimes(p + "q", &days), 0)
        let q = try XCTUnwrap(FileOffer.gather([p + "q"])); XCTAssertEqual(q.read(0, 0, 4), Array("1111".utf8)); let w = try XCTUnwrap(FileHandle(forWritingAtPath: p + "q")); try w.seekToEnd(); w.write(Data("22".utf8)); XCTAssertNil(q.read(0, 0, 4))
        XCTAssertNotNil(FileOffer.gather(["/private/etc/hosts"])); XCTAssertEqual(FileOffer.gather(["/etc/hosts"])?.items.map(\.name), ["hosts"]); symlink("/etc/hosts", p + "l"); XCTAssertEqual(FileOffer.gather([p + "l"])?.items.map(\.folder), [false])
        let e = d.path + "/etc"; symlink("/etc/ssh", e); XCTAssertEqual(FileOffer.gather([e])?.items.first?.name, "etc", "a link into /private")
        try put("locked/no/x", "1"); chmod(d.path + "/locked/no", 0); XCTAssertNil(FileOffer.gather([d.path + "/locked"]), "a copy with a hole must not look whole"); chmod(d.path + "/locked/no", 0o700)
        XCTAssertNil(FileOffer.gather([])); XCTAssertNil(FileOffer.gather([d.path + "/none"])); XCTAssertNil(FileOffer.gather(["/dev/null"]), "nothing that can be copied")
        let long = String(repeating: "x", count: 200); try put("deep/\(long)/\(long)", "1"); XCTAssertNil(FileOffer.gather([d.path + "/deep"]), "Windows could not store it")
        XCTAssertNil(FileOffer((0...FileOffer.most).map { .init(name: "\($0)", size: 0, folder: false, written: 0) }) { _, _, _ in nil })
    }
    /// Over a real link: a file larger than any buffer arrives whole, and a key typed meanwhile is not behind it.
    func testAFileOverTheLink() throws {
        let d = try temp(), size = 24 << 20; var g = SystemRandomNumberGenerator(); let data = (0..<(size / 8)).flatMap { _ in withUnsafeBytes(of: g.next()) { Array($0) } }; try Data(data).write(to: d.appendingPathComponent("big.bin"))
        let c = try t.session(), done = expectation(description: "file"), got = RemoteTests.Box(), pasted = RemoteTests.Box()
        let hello = wire(7, Self.can) + wire(1, []), ok = wire(3, []), list = wire(4, le(0xC0BC)), piece = 4 << 20, asks = stride(from: 0, to: size, by: piece).map { wire(8, le($0 / piece, 0, 2, $0, 0, piece)) }
        let port = t.server { s in
            func say(_ b: [UInt8]) { _ = b.withUnsafeBytes { write(s, $0.baseAddress!, b.count) } }
            say(hello); var o: [UInt8] = [], b = [UInt8](repeating: 0, count: 1 << 16), file: [UInt8] = [], before = 0, seen = false; file.reserveCapacity(size)
            var small = Int32(1 << 16); setsockopt(s, SOL_SOCKET, SO_RCVBUF, &small, 4)
            while file.count < size {
                let n = read(s, &b, b.count); if n <= 0 { break }; o += b[..<n]
                // A key is a short fast-path message between the pieces.
                var clean: [UInt8] = [], at = 0
                while at + 4 <= o.count { if o[at] == 3 { let k = Int(o[at + 2]) << 8 | Int(o[at + 3]); if at + k > o.count { break }; clean += o[at..<(at + k)]; at += k } else { if !seen { seen = true; before = file.count + clean.count }; at += Int(o[at + 1] & 0x7F) << 8 | Int(o[at + 2]) } }
                let rest = Array(o[at...]); let m = Self.messages(&clean); o = clean + rest
                for x in m { switch x.type { case 2 where !x.body.isEmpty: say(ok + list); case 5: say(asks.flatMap { $0 }); got.add("asked"); case 9: file += x.body[4...]; default: break } }
            }
            got.add(file == data ? "whole" : "broken \(file.count)"); got.add(seen && before < size / 2 ? "key in time" : "key late \(seen) \(before)"); done.fulfill()
        }
        let link = RemoteLink(host: "127.0.0.1", port: port, engine: c), offer = try XCTUnwrap(FileOffer.gather([d.path + "/big.bin"]))
        link.start(); defer { link.stop() }
        func until(_ ok: () -> Bool) { let t = Date(); while !ok(), Date().timeIntervalSince(t) < 20 { RunLoop.current.run(until: Date() + 0.005) } }
        let can = RemoteTests.Box(); until { link.run { if ($0 as! RDPClient).takesFiles { can.add("") } }; return !can.all.isEmpty }
        link.type { _ = ($0 as! RDPClient).offerFiles(offer, text: nil) { pasted.add("") } }
        until { got.all.contains("asked") }; link.type { $0.key(.shift, down: true) }
        wait(for: [done], timeout: 40); XCTAssertEqual(got.all, ["asked", "whole", "key in time"]); XCTAssertEqual(pasted.all.count, 1)
    }
    /// ⌘V in the view: files go as files to RDP, as before to VNC, and too much is refused aloud.
    @MainActor func testPasteFromFinder() throws {
        let d = try temp(); try Data("hi".utf8).write(to: d.appendingPathComponent("a.txt")); let b = NSPasteboard(name: .init("sheep-remote-test-\(UUID().uuidString)")); defer { b.releaseGlobally() }
        let got = RemoteTests.Box(), hello = wireHello()
        let port = t.server { s in var b = [UInt8](repeating: 0, count: 1 << 16), o: [UInt8] = []; _ = hello.withUnsafeBytes { write(s, $0.baseAddress!, hello.count) }
            while true { let n = read(s, &b, b.count); if n <= 0 { return }; o += b[..<n]; for m in Self.messages(&o) where m.type == 2 { got.add("\(m.body.count)") } } }
        let v = RemoteDesktopView(frame: NSRect(x: 0, y: 0, width: 64, height: 64)), w = NSWindow(contentRect: v.frame, styleMask: .borderless, backing: .buffered, defer: false); w.isReleasedWhenClosed = false; w.contentView!.addSubview(v)
        let link = RemoteLink(host: "127.0.0.1", port: port, engine: try t.session()); v.link = link; link.start(); defer { link.stop() }; v.start()
        var beeps = 0; v.board = b; v.refuse = { beeps += 1 }
        func until(_ ok: () -> Bool) { let t = Date(); while !ok(), Date().timeIntervalSince(t) < 10 { RunLoop.current.run(until: Date() + 0.01) } }
        let can = RemoteTests.Box(); until { link.run { if ($0 as! RDPClient).takesFiles { can.add("") } }; return !can.all.isEmpty && got.all == ["0"] }
        b.clearContents(); b.writeObjects([d.appendingPathComponent("a.txt") as NSURL]); v.paste(nil); until { got.all.count > 1 }; XCTAssertEqual(beeps, 0); let n = try XCTUnwrap(Int(got.all.last!)); XCTAssertTrue([46, 52].contains(n), "\(n): the file, perhaps its name")
        b.clearContents(); b.writeObjects([d.appendingPathComponent("gone") as NSURL]); v.paste(nil); until { beeps > 0 }; XCTAssertEqual(beeps, 1); XCTAssertEqual(got.all.count, 2)
    }
    func wireHello() -> [UInt8] { wire(7, Self.can) + wire(1, []) }
    func wire(_ type: UInt8, _ body: [UInt8]) -> [UInt8] {
        let m = [type, 0, type == 3 ? 1 : 0, 0] + le(body.count) + body, b = le(m.count, 3) + m, n = b.count + 15
        return [3, 0, UInt8(n >> 8), UInt8(n & 255), 2, 0xF0, 0x80, 0x68, 0, 1, 3, 0xEC, 0x70, 0x80 | UInt8(b.count >> 8), UInt8(b.count & 255)] + b
    }
    /// A file that went away is left out; one whose name could not be read refuses the paste.
    func testANameThatIsNoTextIsNoFileThatWentAway() {
        XCTAssertTrue(FileOffer.left("/a/b", ENOENT)); XCTAssertFalse(FileOffer.left("/a/\u{FFFD}", ENOENT)); XCTAssertFalse(FileOffer.left("/a/b", EACCES))
    }
}
