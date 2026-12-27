import XCTest
@testable import SheepRemote
@testable import SheepRemoteCore

final class RDPTests: XCTestCase {
    func hex(_ s: String) -> [UInt8] { let c = s.filter(\.isHexDigit); return stride(from: 0, to: c.count, by: 2).map { i in UInt8(c.dropFirst(i).prefix(2), radix: 16)! } }
    /// MS-NLMP 4.2.4: Microsoft's own worked example, byte for byte.
    func testNTLMv2PublishedExample() throws {
        XCTAssertEqual(NTLM.ntowfv2("Password", "User", "Domain"), hex("0c868a403bfd7a93a3001ef22ef02e3f"))
        let challenge = hex("4e544c4d53535000020000000c000c003800000033828ae20123456789abcdef00000000000000002400240044000000060070170000000f53006500720076006500720002000c0044006f006d00610069006e0001000c0053006500720076006500720000000000")
        let n = NTLM(user: "User", password: "Password", domain: "Domain", host: "x"); _ = n.negotiate()
        let m = try n.authenticate(challenge, clientChallenge: [UInt8](repeating: 0xAA, count: 8), sessionKey: [UInt8](repeating: 0x55, count: 16), time: [UInt8](repeating: 0, count: 8), workstation: "COMPUTER", example: true)
        let want = hex("4e544c4d5353500003000000180018006c00000054005400840000000c000c00480000000800080054000000100010005c00000010001000d8000000358288e20501280a0000000f44006f006d00610069006e00550073006500720043004f004d0050005500540045005200 86c35097ac9cec102554764a57cccc19aaaaaaaaaaaaaaaa 68cd0ab851e51c96aabc927bebef6a1c 01010000000000000000000000000000aaaaaaaaaaaaaaaa0000000002000c0044006f006d00610069006e0001000c005300650072007600650072000000000000000000 c5dad2544fc9799094ce1ce90bc9d03e")
        XCTAssertEqual(m.count, want.count)
        // 60..<64 = negotiated flags, 64..<72 = the OS version: ours differ from the example's by design.
        XCTAssertEqual(Array(m[..<60]), Array(want[..<60])); XCTAssertEqual(Array(m[72...]), Array(want[72...]))
        XCTAssertEqual(n.wrap(utf16("Plaintext")), hex("010000007fb38ec5c55d497600000000 54e50165bf1936dc996020c1811b0f06fb5f"))
    }
    /// We play the server. The password may only leave after the server has proved it holds the TLS key.
    func testCredSSPHandsOverThePasswordOnlyToTheKeyHolder() throws {
        let challenge = hex("4e544c4d53535000020000000c000c003800000035828ae20123456789abcdef00000000000000002400240044000000060070170000000f53006500720076006500720002000c0044006f006d00610069006e0001000c0053006500720076006500720000000000")
        for honest in [true, false] {
            let pub = [UInt8](repeating: 0x42, count: 270), n = NTLM(user: "User", password: "S3cret", domain: "", host: "h"), c = CredSSP(n, publicKey: pub)
            _ = c.start()
            let step1 = try c.receive(der(0x30, der(0xA0, der(2, [6])) + der(0xA1, der(0x30, der(0x30, der(0xA0, der(4, challenge)))))))
            XCTAssertFalse(step1.done)
            let nonce = Array(step1.send.suffix(32))
            func k(_ s: String) -> [UInt8] { md5(n.exported + Array(s.utf8) + [0]) }
            func sealed(_ m: [UInt8]) -> [UInt8] {
                let r = RC4(k("session key to server-to-client sealing key magic constant")), d = r.run(m)
                return [1, 0, 0, 0] + r.run(Array(hmacMD5(k("session key to server-to-client signing key magic constant"), [0, 0, 0, 0] + m)[..<8])) + [0, 0, 0, 0] + d
            }
            let proof = sha256(Array("CredSSP Server-To-Client Binding Hash\0".utf8) + nonce + (honest ? pub : [UInt8](repeating: 0x43, count: 270)))
            let reply = der(0x30, der(0xA0, der(2, [6])) + der(0xA3, der(4, sealed(proof))))
            if honest {
                let last = try c.receive(reply); XCTAssertTrue(last.done)
                // What the server unseals: message 1 of the client's stream, after the 32-byte binding hash and its checksum.
                var t = In(last.send), s = try t.der(0x30); _ = try s.der(0xA0); var a = try s.der(0xA2), o = try a.der(4); let box = try o.take(o.left)
                let r = RC4(k("session key to client-to-server sealing key magic constant")); _ = r.run([UInt8](repeating: 0, count: 40))
                let plain = r.run(Array(box[16...])), pw = utf16("S3cret")
                XCTAssertTrue((0...(plain.count - pw.count)).contains { Array(plain[$0..<($0 + pw.count)]) == pw })
            } else { XCTAssertThrowsError(try c.receive(reply)) }
        }
    }
    /// Windows 11 never answered when the credentials and the next message shared one TLS record.
    func testCredentialsLeaveInAPieceOfTheirOwn() throws {
        let c = RDPClient(.init(host: "h", user: "u", password: "p", width: 64, height: 64)), pub: [UInt8] = [1, 2, 3]; _ = c.takeOutput()
        func feed(_ b: [UInt8]) throws { try b.withUnsafeBufferPointer { try c.feed($0) } }
        try feed(hex("030000130ed000001234000200080002000000")); XCTAssertTrue(c.wantsTLS); c.tlsReady(publicKey: pub); _ = c.takeOutput()
        let challenge = hex("4e544c4d53535000020000000c000c003800000035828ae20123456789abcdef00000000000000002400240044000000060070170000000f53006500720076006500720002000c0044006f006d00610069006e0001000c0053006500720076006500720000000000")
        try feed(der(0x30, der(0xA0, der(2, [6])) + der(0xA1, der(0x30, der(0x30, der(0xA0, der(4, challenge)))))))
        let nonce = Array(c.takeOutput().suffix(32)), n = try XCTUnwrap(c.credssp).ntlm
        func k(_ s: String) -> [UInt8] { md5(n.exported + Array(s.utf8) + [0]) }
        let m = sha256(Array("CredSSP Server-To-Client Binding Hash\0".utf8) + nonce + pub), r = RC4(k("session key to server-to-client sealing key magic constant")), d = r.run(m)
        let sum = r.run(Array(hmacMD5(k("session key to server-to-client signing key magic constant"), [0, 0, 0, 0] + m)[..<8]))
        try feed(der(0x30, der(0xA0, der(2, [6])) + der(0xA3, der(4, [1, 0, 0, 0] + sum + [0, 0, 0, 0] + d))))
        let first = c.takeOutput(), second = c.takeOutput()
        XCTAssertEqual(first.first, 0x30); XCTAssertEqual(first.count, 2 + Int(first[1])); XCTAssertEqual(Array(second.prefix(2)), [3, 0]); XCTAssertEqual(c.takeOutput(), [])
    }
    func testWeakNTLMIsRefused() {
        var c = hex("4e544c4d53535000020000000c000c003800000033828ae20123456789abcdef00000000000000002400240044000000060070170000000f") + [UInt8](repeating: 0, count: 48)
        c[22] &= ~8   // no extended session security
        XCTAssertThrowsError(try NTLM(user: "u", password: "p", domain: "", host: "h").authenticate(c))
    }
    func testConnectInitialMatchesThePublishedLayout() {
        let b = RDPClient.connectInitial([UInt8](repeating: 7, count: 300))
        XCTAssertEqual(Array(b[..<4]), [0x7F, 0x65, 0x82, UInt8((b.count - 5) >> 8)])
        XCTAssertTrue(b.starts(with: Array(b[..<5]) + hex("040101040101 0101ff 3019020122020102020100020101020100020101020 2ffff020102 3019020101020101020101020101020100020101020 20420020102 301c0202ffff0202fc170202ffff0201010201000201010202ffff020102")))
    }
    /// Expected value computed by Python's pow().
    func testModPow() {
        let n = hex("457c769f39d8644199c0e5bdbcfbc85b37ce91cbde1fc1b0ea6b44f130436dd729fe69bd9e8ceba6a07d1dec25b1b087efe26c07ff0d21d7db0b33777738a5c6"), m = hex("74d37ff136eac13f553223a63841460d3b6aa1e68d682728f610fb1c7fd92d5fa2e81478007152dea8651f3fce597961")
        XCTAssertEqual(modPow(m, 65537, n), hex("2d87995053c0e099d231f85f74e5cfc80da7ad27b485ddadf4cf4f95fa914807cfd7b0ce8c21bd6d1419da75c5807ba113c210b7275fe0ca1de36c3ce2fcda9c"))
        XCTAssertEqual(modPow(m, 3, n), hex("87817fc1a71c7f3fa0de1f8a2bef412f81b6ae84e2883f04fb6d87f26eaaece3915ebb70b4661e59a769e4779e5b933e0682e044ce89f046878c56fd841fad34"))
    }
    /// Plays the server: request → client's answer → sealed challenge → the client's sealed reply is checked.
    func testLicenceExchange() throws {
        let l = License(user: "u", machine: "m", clientRandom: [UInt8](repeating: 1, count: 32), premaster: [UInt8](repeating: 2, count: 48)), sr = [UInt8](repeating: 3, count: 32)
        var key = Out(); key.le32(0x31415352); key.le32(72); key.le32(512); key.le32(63); key.le32(65537); key.raw([UInt8](repeating: 0xF1, count: 64)); key.zero(8)
        var cert = Out(); cert.le32(1); cert.le32(1); cert.le32(1); cert.le16(6); cert.le16(key.b.count); cert.raw(key.b)
        var q = Out(sr); q.le32(0); q.le32(0); q.le32(0); q.raw(License.blob(13, [1, 0, 0, 0])); q.raw(License.blob(3, cert.b)); q.le32(0)
        var i = In(q.b); let a = try l.receive(1, &i); XCTAssertEqual(a.send?[4], 0x13); XCTAssertFalse(a.done)
        let k = License.keys(premaster: l.premaster, client: l.clientRandom, server: sr), c: [UInt8] = [9, 8, 7]
        var p = In([0, 0, 0, 0] + License.blob(9, RC4(k.key).run(c)) + License.mac(k.mac, c)); let r = try XCTUnwrap(try l.receive(2, &p).send)
        var o = In(Array(r[12...])); let data = RC4(k.key).run(try o.take(11)); XCTAssertEqual(Array(data.suffix(3)), c)
        var bad = In([0, 0, 0, 0] + License.blob(9, RC4(k.key).run(c)) + [UInt8](repeating: 0, count: 16)); XCTAssertThrowsError(try l.receive(2, &bad))
        var err = In([7, 0, 0, 0, 2, 0, 0, 0]); XCTAssertTrue(try l.receive(0xFF, &err).done)
    }
    func testPlanar() throws {
        // 3x2, no alpha, RLE: rows bottom-up; second row as zig-zag deltas.
        let fb = Framebuffer(width: 3, height: 2); var s: [UInt8] = []
        let b: [UInt8] = [0x30, 0x30, 10, 20, 30, 0x30, 2, 1, 0, 0x13, 5 ^ 0, 0x13, 0] 
        XCTAssertThrowsError(try Planar.decode(b, 0, b.count, w: 3, h: 2, visible: Rect(0, 0, 3, 2), into: fb, scratch: &s))
        let g: [UInt8] = [0x30, 0x30, 10, 20, 30, 0x30, 2, 1, 0, 0x30, 5, 5, 5, 0x03, 0x30, 7, 8, 9, 0x03]
        try Planar.decode(g, 0, g.count, w: 3, h: 2, visible: Rect(0, 0, 3, 2), into: fb, scratch: &s)
        XCTAssertEqual((0..<6).map { fb.px[$0] & 0xFFFFFF }, [0x0B0507, 0x130508, 0x1E0509, 0x0A0507, 0x140508, 0x1E0509])
    }
    func testGarbageNeverTraps() {
        var seed: UInt64 = 9; func r() -> UInt8 { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return UInt8(seed >> 56) }
        let fb = Framebuffer(width: 64, height: 64); var s: [UInt8] = []
        for _ in 0..<5000 { let b = [0x10 | r() & 0x2F] + (0..<200).map { _ in r() }; _ = try? Planar.decode(b, 0, b.count, w: 16, h: 9, visible: Rect(0, 0, 16, 9), into: fb, scratch: &s) }
        for _ in 0..<5000 {
            let c = RDPClient(.init(host: "h", user: "u", password: "p", width: 64, height: 64)); _ = c.takeOutput()
            let cc = hex("030000130ed000001234000200080001000000"); _ = try? cc.withUnsafeBufferPointer { try c.feed($0) }; c.tlsReady(publicKey: [])
            let n = 8 + Int(r()) % 60; let m: [UInt8] = [3, 0, 0, UInt8(n), 2, 0xF0, 0x80] + (0..<(n - 7)).map { _ in r() }; _ = try? m.withUnsafeBufferPointer { try c.feed($0) }
        }
    }
}
