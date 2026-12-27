import CommonCrypto
import XCTest
@testable import SheepRemote
@testable import SheepRemoteCore

/// Logins, clipboard, wheel, layout and the live link (a loopback server of our own).
final class RemoteTests: XCTestCase {
    func hex(_ s: String) -> [UInt8] { let c = s.filter(\.isHexDigit); return stride(from: 0, to: c.count, by: 2).map { i in UInt8(c.dropFirst(i).prefix(2), radix: 16)! } }
    func feed(_ c: RemoteEngine, _ b: [UInt8]) throws { try b.withUnsafeBufferPointer { try c.feed($0) } }
    static let hello = Array("RFB 003.008\n".utf8)

    // MARK: VNC login
    /// The classic DES example (key 0123456789ABCDEF), fed as the password whose mirrored bits are that key.
    func testVNCPasswordIsDESWithMirroredKeyBits() {
        let key = hex("0123456789ABCDEF"), pw = String(decoding: key.map { b in UInt16((0..<8).reduce(0 as UInt8) { $0 | (b >> $1 & 1) << (7 - $1) }) }, as: UTF16.self)
        XCTAssertEqual(VNCAuth.response(password: pw, challenge: hex("4e6f772069732074") + hex("68652074696d6520")), hex("3fa40e8a984d4815") + hex("6a271787ab8883f9"))
    }
    func testVNCPasswordFlow() throws {
        let c = RFBClient(); _ = c.takeOutput()
        try feed(c, Self.hello + [2, 16, 2]); XCTAssertEqual(c.takeOutput().last, 2); XCTAssertNil(c.wantsLogin)
        let ch = (0..<16).map { UInt8($0) }; try feed(c, ch)
        XCTAssertEqual(c.wantsLogin, .password); XCTAssertEqual(c.takeOutput(), [], "nothing leaves before the user answers")
        c.login(user: "", password: "secret"); XCTAssertEqual(c.takeOutput(), VNCAuth.response(password: "secret", challenge: ch)); XCTAssertNil(c.wantsLogin)
        XCTAssertThrowsError(try feed(c, [0, 0, 0, 1, 0, 0, 0, 3] + Array("bad".utf8))) { XCTAssertTrue(($0 as? RemoteError)?.refused == true) }
    }
    func testVNCSavedPasswordAsksNothing() throws {
        let c = RFBClient(password: "x"); try feed(c, Self.hello + [1, 2] + [UInt8](repeating: 7, count: 16)); XCTAssertNil(c.wantsLogin)
        XCTAssertEqual(c.takeOutput().suffix(16), VNCAuth.response(password: "x", challenge: [UInt8](repeating: 7, count: 16)).suffix(16))
    }
    func testVNCOldVersions() throws {
        let a = RFBClient(); try feed(a, Array("RFB 003.003\n".utf8) + [0, 0, 0, 1]); XCTAssertEqual(a.takeOutput(), Array("RFB 003.003\n".utf8) + [1])
        let b = RFBClient(); try feed(b, Array("RFB 003.007\n".utf8) + [1, 1]); XCTAssertEqual(b.takeOutput(), Array("RFB 003.007\n".utf8) + [1, 1])
        let m = RFBClient(); try feed(m, Array("RFB 003.889\n".utf8)); XCTAssertEqual(m.takeOutput(), Array("RFB 003.889\n".utf8)); XCTAssertEqual(m.farEnd, .mac)
    }
    func testVNCSecurityChoice() {
        XCTAssertEqual(RFBClient.choose([2, 30], hasUser: true), 30); XCTAssertEqual(RFBClient.choose([2, 30], hasUser: false), 2)
        XCTAssertEqual(RFBClient.choose([30, 33], hasUser: false), 30); XCTAssertEqual(RFBClient.choose([30, 1], hasUser: true), 1); XCTAssertNil(RFBClient.choose([5, 6], hasUser: true))
    }
    /// We play the Mac: the shared secret must open the box, and name and password must be in it.
    func testMacLogin() throws {
        let p = hex("FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7EDEE386BFB5A899FA5AE9F24117C4B1FE649286651ECE65381FFFFFFFFFFFFFFFF")
        let n = p.count, le = Array(p.reversed()), x = [UInt8](repeating: 0x5A, count: 32), g: [UInt8] = [2] + [UInt8](repeating: 0, count: n - 1)
        let pub = Array(modPow(g, exponent: x, le).reversed())
        let c = RFBClient(user: "nok", password: "p@ss"); try feed(c, Array("RFB 003.889\n".utf8) + [1, 30] + [0, 2, 0, UInt8(n)] + p + pub)
        let out = Array(c.takeOutput().dropFirst(13)); XCTAssertEqual(out.count, 128 + n)
        let shared = Array(modPow(Array(out[128...].reversed()), exponent: x, le).reversed())
        let plain = commonCrypt(CCAlgorithm(kCCAlgorithmAES), md5(shared), Array(out[..<128]), decrypt: true)
        XCTAssertEqual(plain.prefix(4), [0x6E, 0x6F, 0x6B, 0]); XCTAssertEqual(plain[64..<69], [0x70, 0x40, 0x73, 0x73, 0])
        let bad = RFBClient(user: "a", password: "b"); XCTAssertThrowsError(try feed(bad, Array("RFB 003.889\n".utf8) + [1, 30, 0, 2, 0xFF, 0xFF]))
    }
    func desktop() throws -> RFBClient {
        let c = RFBClient(); try feed(c, Self.hello + [1, 1, 0, 0, 0, 0] + [0, 8, 0, 4] + [UInt8](repeating: 0, count: 16) + [0, 0, 0, 0]); _ = c.takeOutput(); return c
    }
    func testVNCWheelTextClipboard() throws {
        let c = try desktop(); c.pointer(x: 1, y: 1, buttons: 1); _ = c.takeOutput()
        c.wheel(x: 1, y: 1, dx: 0, dy: 120); XCTAssertEqual(c.takeOutput(), [5, 9, 0, 1, 0, 1, 5, 1, 0, 1, 0, 1], "a held button stays held")
        c.text("ก"); XCTAssertEqual(c.takeOutput(), [4, 1, 0, 0, 1, 0, 0x0E, 1, 4, 0, 0, 0, 1, 0, 0x0E, 1])
        var ran = 0; XCTAssertTrue(c.offerClipboard("é") { ran += 1 }); XCTAssertEqual(c.takeOutput(), [6, 0, 0, 0, 0, 0, 0, 1, 0xE9])
        XCTAssertFalse(c.offerClipboard("ไทย") { ran += 1 }); XCTAssertEqual(c.takeOutput(), [], "Latin-1 cannot carry it"); XCTAssertEqual(ran, 1, "and the chord would paste the old text")
        var got = ""; c.onClipboard = { got = $0 }; try feed(c, [3, 0, 0, 0, 0, 0, 0, 2, 104, 105]); XCTAssertEqual(got, "hi"); _ = c.takeOutput()
        XCTAssertTrue(c.offerClipboard("hi") { ran += 1 }); XCTAssertEqual(ran, 2); XCTAssertEqual(c.takeOutput(), [], "its own text is not sent back")
    }

    // MARK: RDP
    func testRDPAsksForALoginOnlyAfterTLSAndSplitsTheDomain() throws {
        let c = RDPClient(.init(host: "h", user: "", password: nil, width: 64, height: 64)); _ = c.takeOutput()
        try feed(c, hex("030000130ed000001234000200080002000000")); XCTAssertTrue(c.wantsTLS); XCTAssertNil(c.wantsLogin)
        c.tlsReady(publicKey: [1]); XCTAssertEqual(c.wantsLogin, .userAndPassword); XCTAssertEqual(c.takeOutput(), [])
        c.login(user: "CORP\\nok", password: "p"); XCTAssertNil(c.wantsLogin); XCTAssertEqual(c.takeOutput().first, 0x30)
        XCTAssertEqual(c.credssp?.ntlm.domain, "CORP"); XCTAssertEqual(c.credssp?.ntlm.user, "nok")
        // A saved DOMAIN\\user whose password is asked: the same name comes back whole.
        let s = RDPClient(.init(host: "h", user: "CORP\\nok", password: nil, width: 64, height: 64)); _ = s.takeOutput(); try feed(s, hex("030000130ed000001234000200080002000000")); s.tlsReady(publicKey: [1])
        s.login(user: "CORP\\nok", password: "p"); XCTAssertEqual(s.credssp?.ntlm.domain, "CORP"); XCTAssertEqual(s.credssp?.ntlm.user, "nok")
        let u = RDPClient.Config(host: "h", user: "nok@corp.com", password: "", width: 1, height: 1); XCTAssertEqual(u.user, "nok@corp.com"); XCTAssertEqual(u.domain, "")
    }
    /// A whole session with TLS security, server side played by hand: channels, clipboard both ways, wheel.
    func session(dynamic: Bool = false, graphics: Bool = true, width: Int = 64, height: Int = 64, scale: Int = 100) throws -> RDPClient {
        var cfg = RDPClient.Config(host: "h", user: "u", password: "p", width: width, height: height, scale: scale); cfg.graphics = graphics
        let c = RDPClient(cfg); _ = c.takeOutput()
        try feed(c, hex("030000130ed000001234000200080001000000")); c.tlsReady(publicKey: [1]); _ = c.takeOutput()
        func tpkt(_ b: [UInt8]) -> [UInt8] { let n = b.count + 7; return [3, 0, UInt8(n >> 8), UInt8(n & 255), 2, 0xF0, 0x80] + b }
        let net: [UInt8] = dynamic ? [3, 0x0C, 12, 0, 0xEB, 3, 2, 0, 0xEC, 3, 0xED, 3] : [3, 0x0C, 12, 0, 0xEB, 3, 1, 0, 0xEC, 3, 0, 0], sec: [UInt8] = [2, 0x0C, 12, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        let gcc = Array("....McDn".utf8) + [UInt8(net.count + sec.count)] + sec + net
        try feed(c, tpkt([0x7F] + der(0x66, der(10, [0]) + der(2, [0]) + der(0x30, []) + der(4, gcc)))); _ = c.takeOutput()
        try feed(c, tpkt([0x2E, 0, 0, 6])); for _ in 0..<(dynamic ? 4 : 3) { try feed(c, tpkt([0x3E, 0, 0, 6, 0, 0, 0, 0])) }
        _ = c.takeOutput()
        func io(_ b: [UInt8]) throws { try feed(c, tpkt([0x68, 0, 1, 3, 0xEB, 0x70, 0x80 | UInt8(b.count >> 8), UInt8(b.count & 255)] + b)) }
        try io([0x80, 0, 0, 0, 0xFF, 3, 16, 0, 7, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0])
        try io([22, 0, 0x11, 0, 0xEA, 3, 1, 0, 0, 0, 4, 0, 4, 0, 1, 2, 3, 4, 0, 0, 0, 0]); XCTAssertFalse(c.takeOutput().isEmpty)
        try io([26, 0, 0x17, 0, 0xEA, 3, 1, 0, 0, 0, 0, 1, 12, 0, 40, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]); XCTAssertTrue(c.ready); _ = c.takeOutput()
        return c
    }
    func clip(_ c: RDPClient, _ type: UInt8, _ flags: UInt8, _ body: [UInt8]) throws {
        let m = [type, 0, flags, 0, UInt8(body.count & 255), UInt8(body.count >> 8), 0, 0] + body
        for (i, part) in [m[..<5], m[5...]].enumerated() {
            let b = [UInt8(m.count & 255), UInt8(m.count >> 8), 0, 0, i == 0 ? 1 : 2, 0, 0, 0] + part, n = b.count + 15
            try feed(c, [3, 0, UInt8(n >> 8), UInt8(n & 255), 2, 0xF0, 0x80, 0x68, 0, 1, 3, 0xEC, 0x70, 0x80 | UInt8(b.count >> 8), UInt8(b.count & 255)] + b)
        }
    }
    /// The clipboard messages in what the client sent: (type, flags, body).
    func clips(_ o: [UInt8]) -> [(Int, Int, [UInt8])] {
        var at = 0, r: [(Int, Int, [UInt8])] = []
        while at < o.count, o[at] == 3 { let n = Int(o[at + 2]) << 8 | Int(o[at + 3]), p = Array(o[at..<(at + n)]); at += n; if p[10] == 3, p[11] == 0xEC { XCTAssertEqual(p[19] & 0x10, 0x10, "Windows ignores a piece without it"); let b = Array(p[23...]); r.append((Int(b[0]), Int(b[2]), Array(b[8...]))) } }
        return r
    }
    func testRDPClipboard() throws {
        let c = try session(); var got: [String] = [], pasted = 0; c.onClipboard = { got.append($0) }
        XCTAssertTrue(c.offerClipboard("early") { pasted += 1 }); XCTAssertEqual(pasted, 1); XCTAssertEqual(c.takeOutput(), [], "no channel yet: the keys go, the text does not")
        try clip(c, 7, 0, [1, 0, 0, 0, 1, 0, 12, 0, 2, 0, 0, 0, 2, 0, 0, 0]); XCTAssertTrue(c.longNames)
        try clip(c, 1, 0, []); var o = clips(c.takeOutput()); XCTAssertEqual(o.map(\.0), [7, 2]); XCTAssertEqual(o[1].2, [], "nothing of the Mac's clipboard is announced on its own")
        // Paste: announce, wait for the answer, then the keys; the text only when asked for.
        XCTAssertTrue(c.offerClipboard("สวัสดี\nx") { pasted += 1 }); o = clips(c.takeOutput()); XCTAssertEqual(o.first?.2, [13, 0, 0, 0, 0, 0]); XCTAssertEqual(pasted, 1)
        try clip(c, 3, 1, []); XCTAssertEqual(pasted, 2)
        try clip(c, 4, 0, [13, 0, 0, 0]); o = clips(c.takeOutput()); XCTAssertEqual(o.first?.0, 5); XCTAssertEqual(o.first?.2, utf16("สวัสดี\r\nx") + [0, 0])
        c.key(.control, down: false); _ = c.takeOutput()
        // Copied over there: fetched at once, and our old text is no longer on offer.
        try clip(c, 2, 0, [13, 0, 0, 0, 0, 0]); o = clips(c.takeOutput()); XCTAssertEqual(o.map(\.0), [3, 4])
        try clip(c, 5, 1, utf16("ไทย\r\nb") + [0, 0]); XCTAssertEqual(got, ["ไทย\nb"])
        try clip(c, 4, 0, [13, 0, 0, 0]); XCTAssertEqual(clips(c.takeOutput()).first?.1, 2)
        try clip(c, 5, 1, utf16("unasked") + [0, 0]); XCTAssertEqual(got.count, 1)
    }
    func testRDPWheel() throws {
        let c = try session(); c.wheel(x: 3, y: 4, dx: 0, dy: 120); XCTAssertEqual(c.takeOutput(), [4, 0x80, 10, 0x20, 0x78, 2, 3, 0, 4, 0])
        c.wheel(x: 3, y: 4, dx: 0, dy: -40); XCTAssertEqual(Array(c.takeOutput()[4...5]), [0xD8, 3])
        c.wheel(x: 3, y: 4, dx: 0, dy: 1200); let o = c.takeOutput(); XCTAssertEqual(o[0] >> 2, 5); XCTAssertEqual(o.filter { $0 == 0xF0 }.count, 5, "ten notches are ten notches")
        c.wheel(x: 3, y: 4, dx: 2400, dy: 2400); XCTAssertEqual(c.takeOutput().count, 2 * 3 + 20 * 7, "two messages: one holds fifteen")
    }

    // MARK: keys and layout
    func testTextGoesAsKeysOnlyWhenAUSKeyboardWouldTypeIt() {
        func t(_ k: UInt16, _ s: Bool, _ c: String) -> String? { KeyPlan.text(keyCode: k, shift: s, characters: c) }
        XCTAssertNil(t(0, false, "a")); XCTAssertNil(t(0, true, "A")); XCTAssertNil(t(18, true, "!")); XCTAssertNil(t(49, false, " ")); XCTAssertNil(t(36, false, "\r"))
        XCTAssertNil(t(123, false, "\u{F702}")); XCTAssertNil(t(51, false, "\u{7F}")); XCTAssertNil(t(42, true, "|")); XCTAssertNil(t(0, false, ""))
        XCTAssertEqual(t(0, false, "ฟ"), "ฟ"); XCTAssertEqual(t(0, false, "A"), "A"); XCTAssertEqual(t(10, false, "§"), "§"); XCTAssertEqual(t(18, true, "+"), "+")
    }
    func testPlacement() {
        let b = CGSize(width: 1000, height: 600)
        XCTAssertEqual(RemoteDesktopView.place(2000, 1200, in: b, scale: 2), CGRect(x: 0, y: 0, width: 1000, height: 600))
        XCTAssertEqual(RemoteDesktopView.place(1996, 1200, in: b, scale: 2).width, 998)       // 1:1, not stretched
        XCTAssertEqual(RemoteDesktopView.place(640, 400, in: b, scale: 2), CGRect(x: 180, y: 100, width: 640, height: 400))
        XCTAssertEqual(RemoteDesktopView.place(4000, 2400, in: b, scale: 2), CGRect(x: 0, y: 0, width: 1000, height: 600))
        XCTAssertEqual(RemoteDesktopView.place(0, 0, in: b, scale: 2), .zero)
    }

    // MARK: the live link
    /// A one-shot loopback server; `serve` runs on its own thread.
    func server(_ serve: @escaping (Int32) -> Void) -> Int {
        let l = socket(AF_INET, SOCK_STREAM, 0); var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_addr.s_addr = inet_addr("127.0.0.1"); var n = socklen_t(16)
        withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(l, $0, 16); getsockname(l, $0, &n) } }
        listen(l, 1); let port = Int(UInt16(bigEndian: a.sin_port))
        Thread { let s = accept(l, nil, nil); close(l); var on: Int32 = 1; setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &on, 4); serve(s); close(s) }.start(); return port
    }
    /// `all` is a copy of its own: ThreadSanitizer takes a buffer shared by reference count for a race, and its report holds
    /// the writer up for seconds.
    final class Box: @unchecked Sendable {
        let l = NSLock(); private var v: [String] = []
        func add(_ s: String) { l.lock(); v.append(s); l.unlock() }
        var all: [String] { l.lock(); defer { l.unlock() }; return v.map { $0 } }
    }
    func testLinkLogsInTypesInOrderAndEnds() {
        let got = Box(), typed = expectation(description: "typed"), ended = expectation(description: "ended")
        let port = server { s in
            var b = [UInt8](repeating: 0, count: 4096)
            write(s, Self.hello, 12); read(s, &b, 12); write(s, [1, 2] as [UInt8], 2); read(s, &b, 1); write(s, [UInt8](repeating: 1, count: 16), 16); read(s, &b, 16)
            got.add(Array(b[..<16]) == VNCAuth.response(password: "pw", challenge: [UInt8](repeating: 1, count: 16)) ? "right" : "wrong")
            write(s, [0, 0, 0, 0] as [UInt8], 4); read(s, &b, 1); write(s, [0, 8, 0, 4] + [UInt8](repeating: 0, count: 20), 24)
            var all: [UInt8] = []; while all.count < 20 + 32 + 10 + 24 { let n = read(s, &b, 4096); if n <= 0 { break }; all += b[..<n] }
            got.add(all.suffix(24).enumerated().filter { $0.offset % 8 == 7 }.map { String(UnicodeScalar($0.element)) }.joined()); typed.fulfill()
        }
        let link = RemoteLink(host: "127.0.0.1", port: port, engine: RFBClient())
        link.onEvent = { [unowned link] e in
            switch e {
            case .login(.password): got.add("login"); link.login(user: "", password: "pw")
            case .ready: for k in "abc".unicodeScalars { link.type { $0.key(RemoteKey(0, k.value), down: true) } }
            case .ended(let why, let refused): got.add("\(why) \(refused)"); ended.fulfill()
            default: break
            }
        }
        link.start(); wait(for: [typed, ended], timeout: 10); XCTAssertEqual(got.all, ["login", "right", "abc", "the server closed the connection false"])
    }
    func testLinkStopsSilentlyAndRefusedPortSaysSo() {
        let quiet = expectation(description: "no event"); quiet.isInverted = true
        let a = RemoteLink(host: "127.0.0.1", port: server { s in sleep(2) }, engine: RFBClient()); a.onEvent = { _ in quiet.fulfill() }; a.start(); usleep(100_000); a.stop()
        wait(for: [quiet], timeout: 1)
        let l = socket(AF_INET, SOCK_STREAM, 0); var sa = sockaddr_in(); sa.sin_family = sa_family_t(AF_INET); sa.sin_addr.s_addr = inet_addr("127.0.0.1"); var n = socklen_t(16)
        withUnsafeMutablePointer(to: &sa) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(l, $0, 16); getsockname(l, $0, &n) } }; let port = Int(UInt16(bigEndian: sa.sin_port)); close(l)
        let said = expectation(description: "refused"); let b = RemoteLink(host: "127.0.0.1", port: port, engine: RFBClient())
        b.onEvent = { if case .ended(let why, false) = $0, why.contains("refused the connection") { said.fulfill() } }; b.start(); wait(for: [said], timeout: 5)
    }
}
