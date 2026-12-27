import XCTest
import VideoToolbox
import CZ
@testable import SheepRemoteCore

/// The media half of a Mac's High Performance mode: SRTP, RTP, HEVC payloads, reports, the offer, and a whole stream through a bad network.
final class MediaTests: XCTestCase {
    static func hex(_ s: String) -> [UInt8] { let d = s.filter(\.isHexDigit).map { UInt8($0.hexDigitValue!) }; return stride(from: 0, to: d.count, by: 2).map { d[$0] << 4 | d[$0 + 1] } }
    func hex(_ s: String) -> [UInt8] { Self.hex(s) }
    func run(_ from: UInt8, _ n: Int) -> [UInt8] { (0..<n).map { from &+ UInt8(truncatingIfNeeded: $0) } }
    struct Dice: RandomNumberGenerator { var s: UInt64; mutating func next() -> UInt64 { s &+= 0x9E37_79B9_7F4A_7C15; var z = s; z = (z ^ z >> 30) &* 0xBF58_476D_1CE4_E5B9; z = (z ^ z >> 27) &* 0x94D0_49BB_1331_11EB; return z ^ z >> 31 } }

    // MARK: SRTP

    func testKeyDerivationVectors() {
        // RFC 3711 B.3 (AES-128, a 94-byte tag key)
        let k = hex("E1F97A0D3E018BE0D64FA32C06DE4139"), s = hex("0EC675AD498AFEEBB6960B3AABE6")
        XCTAssertEqual(SRTPKeys.derive(key: k, salt: s, label: 0, count: 16), hex("C61E7A93744F39EE10734AFE3FF7A087"))
        XCTAssertEqual(SRTPKeys.derive(key: k, salt: s, label: 2, count: 14), hex("30CBBC08863D8C85D49DB34A9AE1"))
        XCTAssertEqual(SRTPKeys.derive(key: k, salt: s, label: 1, count: 94), hex("CEBE321F6FF7716B6FD4AB49AF256A15 6D38BAA48F0A0ACF3C34E2359E6CDBCE E049646C43D9327AD175578EF7227098 6371C10C9A369AC2F94A8C5FBCDDDC25 6D6E919A48B610EF17C2041E47403576 6B68642C59BBFC2F34DB60DBDFB2"))
        // RFC 6188 7.2 and 7.4
        let K = SRTPKeys(key: hex("f0f04914b513f2763a1b1fa130f10e2998f6f6e43e4309d1e622a0e332b9f1b6"), salt: hex("3b04803de51ee7c96423ab5b78d2"))
        XCTAssertEqual(K.rtp, hex("5ba1064e30ec51613cad926c5a28ef731ec7fb397f70a960653caf06554cd8c4")); XCTAssertEqual(K.rtpSalt, hex("fa31791685ca444a9e07c6c64e93")); XCTAssertEqual(K.rtpTag, hex("fd9c32d39ed5fbb5a9dc96b30818454d1313dc05"))
        let L = SRTPKeys(key: hex("73edc66c4fa15776fb57f9505c17136550ffda71f3e8e5f1"), salt: hex("c8522f3acd4ce86d5add78edbb11"))
        XCTAssertEqual(L.rtp, hex("31874736a8f1143870c26e4857d8a5b2c4a354407faadabb")); XCTAssertEqual(L.rtpSalt, hex("2372b82d639b6d8503a47adc0a6c")); XCTAssertEqual(L.rtpTag, hex("355b10973cd95b9eacf4061c7e1a7151e7cfbfcb"))
    }

    func testKeyStreamVectorsAndOwnAES() {
        // RFC 6188 7.1 and 7.3, both by the platform's cipher and by our own; 65,282 blocks.
        for (key, first, last) in [("57f82fe3613fd170a85ec93c40b1f0922ec4cb0dc025b58272147cc438944a98", "92bdd28a93c3f52511c677d08b5515a49da71b2378a854f67050756ded165bac63c4868b7096d88421b563b8c94c9a31", "cea518c90fd91ced9cbb18c078a547113dbc4814f4da5f00a08772b63c6a046d6eb246913062a16891433e97dd01a57f"),
                                   ("eab234764e517b2d3d160d587d8c86219740f65f99b6bcf7", "35096cba4610028dc1b57503804ce37c5de986291dcce161d5165ec4568f5c9a474a40c77894bc17180202272a4c264d", "d108d1a31a00bad6367ec23eb044b415c8f57129fdeb970b59f917b257662d4ca5dab625811034e8cebdfeb6dc158dd3")] {
            var a = [UInt8](repeating: 0, count: 1_044_512), b = a; let iv = hex("f0f1f2f3f4f5f6f7f8f9fafbfcfd0000")
            a.withUnsafeMutableBytes { _ = CounterCipher(hex(key)).run(salt: Array(iv[..<14]), ssrc: 0, index: 0, $0) }
            b.withUnsafeMutableBytes { SoftAES(hex(key)).counter(iv, $0) }
            XCTAssertEqual(Array(a[..<48]), hex(first)); XCTAssertEqual(Array(a[0xFEFF0..<(0xFEFF0 + 48)]), hex(last)); XCTAssertTrue(a == b)
        }
        var d = Dice(s: 5)
        for n in 0..<200 {
            let key = (0..<[16, 24, 32][n % 3]).map { _ in UInt8.random(in: 0...255, using: &d) }, salt = (0..<14).map { _ in UInt8.random(in: 0...255, using: &d) }, iv = salt + [0, 0]
            var a = (0..<n).map { _ in UInt8.random(in: 0...255, using: &d) }, b = a
            a.withUnsafeMutableBytes { _ = CounterCipher(key).run(salt: salt, ssrc: 0, index: 0, $0) }; b.withUnsafeMutableBytes { SoftAES(key).counter(iv, $0) }; XCTAssertEqual(a, b)
        }
    }

    /// Section 34.8, P1 to P4: keys as they are after derivation.
    func testPacketProtectionVectors() {
        let cipher = CounterCipher(run(0x10, 32)), tag = PacketTag(run(0x60, 20)), salt = run(0xA0, 14), head = run(0xC0, 12), plain = Array("a made-up picture fragment, 41 bytes long".utf8)
        for (roc, seq, enc, t) in [(UInt32(0), UInt64(1), "95 06 a4 be 3b 26 d8 e3 1a ee 1a 94 72 77 87 37 c1 c3 50 ab 51 cb c7 a3 46 b1 5d f1 20 e7 83 20 de c1 b1 64 48 e5 52 c2 95", "a3 62 7b 1f 58 09 96 91 a1 76"),
                                   (0, 65535, "d8 be 18 d8 30 53 7d 4e 28 3a 3b e0 dd 13 e9 1e d9 33 1a c5 cf ae a4 3f 76 95 02 28 f0 d3 f7 f7 9e fd b2 57 95 6f be e0 3e", "4d 66 fc 26 3d eb b5 fd 4e 8b"),
                                   (1, 0, "db 44 9b a6 5c 64 9a 87 93 e5 d1 8b bc 1e da 71 b5 5a 0f a9 67 6e f0 17 28 b1 a7 7e 04 60 64 44 2b a5 e7 f1 ef ab 80 9d ac", "1e f9 68 81 c7 72 93 d7 51 1a"),
                                   (65538, 772, "98 9e 63 e5 1e f9 f0 f1 00 d6 32 6c 28 cb af a0 54 aa f0 f3 a6 f0 be 52 aa de 62 f8 61 37 9e b0 db 09 47 54 74 19 de 19 39", "e5 d9 95 4d 9b 5e f8 f5 5e 3a")] {
            var b = plain; b.withUnsafeMutableBytes { _ = cipher.run(salt: salt, ssrc: 0x0BAD_CAFE, index: UInt64(roc) << 16 | seq, $0) }; XCTAssertEqual(b, hex(enc))
            func made(_ r: UInt32?) -> [UInt8] { var x = tag; (head + b).withUnsafeBytes { x.add($0) }; var o = [UInt8](repeating: 0, count: 10); o.withUnsafeMutableBytes { PacketTag.put(x.short(r), $0.baseAddress!) }; return o }
            XCTAssertEqual(made(roc), hex(t))
            if roc == 1 { XCTAssertEqual(made(0), hex("96 ed d6 d0 39 87 2a 3e 92 62")); XCTAssertEqual(made(nil), hex("7c 14 21 ff 36 36 9d c8 bd 27")) }
        }
    }

    func open(_ s: SRTP, _ b: [UInt8]) -> (bytes: [UInt8], place: UInt64)? { var b = b; return b.withUnsafeMutableBytes { s.open($0) }.map { (Array(b[..<$0.count]), $0.place) } }
    func openReport(_ s: SRTP, _ b: [UInt8]) -> [UInt8]? { var b = b; return b.withUnsafeMutableBytes { s.openReport($0) }.map { Array(b[..<$0]) } }

    /// Section 34.8: from the 46-byte key to whole packets, both kinds, both ways.
    func testWholePacketVectors() throws {
        let down = SRTPKeys(key: run(0xB0, 32), salt: run(0xD0, 14)), up = SRTPKeys(key: run(0x80, 32), salt: run(0xA0, 14))
        XCTAssertEqual(down.rtp, hex("36 17 67 b8 7d 77 b6 9b dd 15 34 15 9e fa 2c e3 08 42 24 aa 0c 45 a7 f0 f9 27 71 bc f2 dc 4d 11")); XCTAssertEqual(down.rtpTag, hex("b6 08 76 55 11 6c fa 64 34 1b f1 6f ae 6d 13 96 ea 88 ee 70")); XCTAssertEqual(down.rtpSalt, hex("c5 95 5a 85 65 7c 1a 69 7c 82 7d 79 d7 81"))
        XCTAssertEqual(down.rtcp, hex("89 09 a7 3c 13 fa ba 9c 50 58 e6 50 13 3f 6d 0d 19 ca bd e6 56 d2 31 db 49 be 4a ca 01 72 54 f0")); XCTAssertEqual(down.rtcpTag, hex("9a f3 07 de 73 d1 0f 70 49 84 21 12 22 3f 9e ee 23 eb 10 36")); XCTAssertEqual(down.rtcpSalt, hex("32 53 a8 1b e9 b2 c8 93 78 83 84 bc ce 36"))
        XCTAssertEqual(up.rtp, hex("77 12 ae 5d e2 31 82 e2 e3 cc 6a 30 6c 0c 7a 0d 67 2e 53 5e c8 28 b4 99 0d 82 f7 c6 45 b9 6c 42")); XCTAssertEqual(up.rtcpSalt, hex("df d6 db 27 dc 5c a6 88 12 5c ea 83 21 0d"))
        let m1 = hex("80 64 ff ff 00 01 5f 90 0b ad ca fe 74 68 65 20 6c 61 73 74 20 62 65 66 6f 72 65 20 74 68 65 20 72 65 73 74 61 72 74")
        let p1 = hex("80 64 ff ff 00 01 5f 90 0b ad ca fe 8c 45 b4 de 33 2a 18 15 62 e8 66 35 ec 93 b7 28 4e 61 0c f6 b4 d6 59 f1 81 8e 7c d7 3b c0 1e 3b 33 50 e9 6c 45")
        let m2 = hex("92 e4 00 00 00 01 6b 48 0b ad ca fe 11 11 11 11 22 22 22 22 be de 00 01 10 aa 00 00 74 68 65 20 66 69 72 73 74 20 61 66 74 65 72 20 69 74")
        let p2 = hex("92 e4 00 00 00 01 6b 48 0b ad ca fe 11 11 11 11 22 22 22 22 be de 00 01 10 aa 00 00 a4 bc cd fa 32 cf 3d 14 28 c3 35 3c bc 54 d8 99 08 54 08 a0 30 40 bc 68 bb 3d 1e a6")
        let s = try SRTP(run(0xB0, 46)), a = open(s, p1), b = open(s, p2)
        XCTAssertEqual(a?.bytes, m1); XCTAssertEqual(a?.place, 65535); XCTAssertEqual(b?.bytes, m2); XCTAssertEqual(b?.place, 65536)
        XCTAssertNil(open(s, p1)); XCTAssertNil(open(s, p2)); XCTAssertEqual(s.seal(m1, round: 0), p1); XCTAssertEqual(s.seal(m2, round: 1), p2)
        // The second alone: the first round was never heard.
        XCTAssertEqual(open(try SRTP(run(0xB0, 46)), p2)?.place, 65536)
        let report = hex("80 c8 00 06 0b ad ca fe e5 a1 c2 00 40 00 00 00 00 01 5f 90 00 00 00 03 00 00 0c 00")
        let r1 = hex("80 c8 00 06 0b ad ca fe bd cf 64 3e 68 f1 a6 1c ab ff b0 27 92 fa 99 c8 7f 0f 19 71 80 00 00 05 dc 4e d6 22 5a 34 67 a2 43 0a"), r2 = report + hex("00 00 00 06 40 94 9d 04 c7 dd 3b 59 52 8d")
        XCTAssertEqual(openReport(s, r1), report); XCTAssertEqual(openReport(s, r2), report); XCTAssertNil(openReport(s, r1)); XCTAssertNil(openReport(s, r2))
        for i in r1.indices { var bad = r1; bad[i] ^= 1; XCTAssertNil(openReport(try SRTP(run(0xB0, 46)), bad)) }
        for i in p1.indices { var bad = p1; bad[i] ^= 0x80; XCTAssertNil(open(try SRTP(run(0xB0, 46)), bad)) }
        for n in 0..<r1.count { XCTAssertNil(open(try SRTP(run(0xB0, 46)), Array(p1[..<n]))); XCTAssertNil(openReport(try SRTP(run(0xB0, 46)), Array(r1.prefix(n)))) }
        let mine = try SRTP(run(0x80, 46)), empty = hex("80 c9 00 01 5e 1f ca 11 81 ca 00 02 5e 1f ca 11 01 01 61 00")
        XCTAssertEqual(mine.sealReport(empty), hex("80 c9 00 01 5e 1f ca 11 43 62 8c d1 68 e6 14 32 91 33 87 96 80 00 00 00 aa 7f fe ff 67 6c 2e 90 96 dc"))
        XCTAssertEqual(mine.sealReport(empty), hex("80 c9 00 01 5e 1f ca 11 3e 93 7c e2 6d 7d bc c6 4a 3c cf bf 80 00 00 01 cd c7 bb 17 13 2c 6e cc 8d f0"))
        XCTAssertNil(try SRTP(run(0x80, 46), reports: 0x8000_0000).sealReport(empty)); XCTAssertThrowsError(try SRTP(run(0, 45)))
    }

    func rtp(_ seq: Int, _ stamp: UInt32 = 0, ssrc: UInt32 = 7, marker: Bool = false, _ load: [UInt8] = [0x02, 1, 0x80, 9]) -> [UInt8] {
        var o = Out([0x80, marker ? 0xE4 : 0x64]); o.be16(seq); for v in [stamp, ssrc] { o.be16(Int(v >> 16)); o.be16(Int(v & 0xFFFF)) }; return o.b + load
    }

    func testRoundsRepeatsAndGaps() throws {
        let key = run(3, 46), mac = try SRTP(key), s = try SRTP(key)
        func send(_ place: Int) -> Bool { open(s, mac.seal(rtp(place & 0xFFFF), round: UInt32(place >> 16))!)?.place == UInt64(place) }
        XCTAssertTrue(send(65000)); XCTAssertFalse(send(65000)); XCTAssertTrue(send(64990)); XCTAssertTrue(send(65000 - 1023)); XCTAssertFalse(send(65000 - 1024))
        XCTAssertTrue(send(65600)); XCTAssertTrue(send(65535)); XCTAssertFalse(send(65535)); XCTAssertTrue(send(65536)); XCTAssertFalse(send(65000))
        XCTAssertTrue(send(65600 + 40_000)); XCTAssertTrue(send(65600 + 40_000 + 90_000))
        // Away for a long time: the fourth packet finds the count again.
        let far = 3_500_000; XCTAssertEqual((0..<6).map { send(far + $0) }, [false, false, false, true, true, true])
        XCTAssertFalse(send(195_600)); XCTAssertTrue(send(far - 5))
        // Forged packets change nothing.
        for i in 0..<500 { var b = mac.seal(rtp(i), round: 60)!; b[b.count - 1] ^= 1; XCTAssertNil(open(s, b)) }
        XCTAssertTrue(send(far + 6))
        // Every place of a long random walk is taken once and only once.
        var d = Dice(s: 1), seen = Set<Int>(), top = 0; let t = try SRTP(key)
        for _ in 0..<20_000 {
            let p = max(0, top + Int.random(in: -1100...60, using: &d)), want = !seen.contains(p) && (p > top || top - p < 1024 || seen.isEmpty)
            XCTAssertEqual(open(t, mac.seal(rtp(p & 0xFFFF), round: UInt32(p >> 16))!)?.place == UInt64(p), want); if want { seen.insert(p); top = max(top, p) }
        }
        // No more than sixteen sources.
        XCTAssertEqual((0..<40).filter { open(t, mac.seal(rtp(1, ssrc: 100 + UInt32($0)), round: 0)!) != nil }.count, 15)
    }

    // MARK: RTP and its payload

    func testHeaderVectors() {
        let load = hex("02 01 00 2a 11 22 33")
        for (b, stamp, ssrc, marker) in [("80 64 12 34 00 01 5f 90 0b ad ca fe 02 01 00 2a 11 22 33", UInt32(90_000), UInt32(0x0BADCAFE), false),
                                         ("b2 e4 ff ff ff ff ff f0 0b ad ca ff 11 11 11 11 22 22 22 22 12 34 00 01 de ad be ef 02 01 00 2a 11 22 33 00 00 03", 0xFFFF_FFF0, 0x0BADCAFF, true)] {
            let b = hex(b), h = b.withUnsafeBytes { RTPHeader($0) }
            XCTAssertEqual(h.map { Array(b[$0.from..<$0.to]) }, load); XCTAssertEqual(h?.stamp, stamp); XCTAssertEqual(h?.ssrc, ssrc); XCTAssertEqual(h?.marker, marker); XCTAssertEqual(h?.type, 100)
            if marker { XCTAssertEqual(h?.mark, 0x1234); XCTAssertEqual(h?.word, 0xDEADBEEF) }
        }
        for bad in ["40 64 12 34 00 01 5f 90 0b ad ca fe 02", "80 64 12 34 00 01 5f 90 0b ad ca fe", "a0 64 12 34 00 01 5f 90 0b ad ca fe 02 00", "a0 64 12 34 00 01 5f 90 0b ad ca fe 02 02", "81 64 12 34 00 01 5f 90 0b ad ca fe 02", "90 64 12 34 00 01 5f 90 0b ad ca fe 12 34 00 01 02 03"] { XCTAssertNil(hex(bad).withUnsafeBytes { RTPHeader($0) }, bad) }
    }

    let sets = [hex("40 01 0c 01"), hex("42 01 01 04 08"), hex("44 01 c0 72")]
    func pack(_ units: [[UInt8]], number: Int?) -> [UInt8] { var o = Out([0x60, 1]); if let number { o.be16(number) }; for u in units { o.be16(u.count); o.raw(u) }; return o.b }

    /// Feeds payloads as packets one ms apart and returns what comes out.
    final class Feed {
        var r: RTPReceiver, seq = 0, now = 1.0; let t: MediaTests
        init(_ t: MediaTests, strips: Int = 1, numbers: RTPReceiver.Numbers? = nil) { self.t = t; r = RTPReceiver(strips: strips, clock: 24_000, numbers: numbers) }
        func packet(_ b: [UInt8], place: Int) -> [VideoUnit] { var o: [VideoUnit] = []; now += 0.001; b.withUnsafeBytes { r.take($0, place: UInt64(place), now: now, into: &o) }; return o }
        func send(_ load: [UInt8], _ stamp: UInt32 = 0, ssrc: UInt32 = 7, marker: Bool = false, lost: Bool = false) -> [VideoUnit] { seq += 1; return lost ? [] : packet(t.rtp(seq, stamp, ssrc: ssrc, marker: marker, load), place: seq) }
        func wait(_ s: Double) -> [VideoUnit] { var o: [VideoUnit] = []; now += s; r.tick(now, into: &o); return o }
    }

    func testPayloadShapes() {
        // Section 34.9, the packets of type 48
        func split(_ s: String) -> [[UInt8]]? { let b = hex("60 01") + hex(s); return b.withUnsafeBytes { p in RTPReceiver.split(p, 4)?.map { Array(b[$0]) } } }
        XCTAssertEqual(split("00 2a 00 03 aa bb cc 00 02 dd ee"), [hex("aa bb cc"), hex("dd ee")])
        for bad in ["00 2a", "00 2a 00 00", "00 2a 00 04 aa bb cc", "00 2a 00 02 dd ee 00", "00 2a 00 01 dd"] { XCTAssertNil(split(bad), bad) }
        for number in [42, nil] as [Int?] {
            let n = number == nil ? "" : "00 2a", f = Feed(self)
            XCTAssertTrue(f.send(pack(sets, number: number)).isEmpty)
            // A key unit of type 19 in three pieces (its first byte has the "first part" bit, which the vector lacks)
            XCTAssertTrue(f.send(hex("62 01 93 \(n) 91 22")).isEmpty); XCTAssertTrue(f.send(hex("62 01 13 \(n) 33")).isEmpty)
            let u = f.send(hex("62 01 53 \(n) 44 55"), marker: true)
            XCTAssertEqual(u.map(\.data), [hex("00 00 00 07 26 01 91 22 33 44 55")]); XCTAssertEqual(u.first?.sets, sets); XCTAssertEqual(u.first?.key, true); XCTAssertEqual(u.first?.last, true)
            // A piece that is first and last, then one unit alone, then two parts of a picture
            XCTAssertEqual(f.send(hex("62 01 c1 \(n) e6"), 400, marker: true).map(\.data), [hex("00 00 00 03 02 01 e6")])
            XCTAssertEqual(f.send(hex("02 01 \(n) 91 22 33"), 800, marker: true).map(\.data), [hex("00 00 00 05 02 01 91 22 33")])
            XCTAssertTrue(f.send(hex("02 01 \(n) 91"), 1200).isEmpty); XCTAssertEqual(f.send(hex("02 01 \(n) 11"), 1200, marker: true).map(\.data), [hex("00 00 00 03 02 01 91 00 00 00 03 02 01 11")])
            XCTAssertNil(f.r.requests.due(f.now))
            // Messages, delimiters and type 50 are no loss and do not reach the decoder.
            XCTAssertTrue(f.send(hex("64 01"), 1600).isEmpty); XCTAssertTrue(f.send(hex("4e 01 \(n) 05 05"), 1600).isEmpty)
            XCTAssertEqual(f.send(hex("02 01 \(n) 92"), 1600, marker: true).map(\.data), [hex("00 00 00 03 02 01 92")]); XCTAssertFalse(f.r.requests.wanted)
            for bad in ["62 01 93 \(n)", "62 01 93", "62 01 b1 \(n) 91", "62 01 13 \(n) 91", "02 01 \(n) 11", "02 01 \(n)", "02"] {
                let g = Feed(self); _ = g.send(pack(sets, number: number)); XCTAssertEqual(g.send(hex("26 01 \(n) 91"), marker: true).count, 1); XCTAssertFalse(g.r.requests.wanted)
                XCTAssertTrue(g.send(hex(bad), 400, marker: true).isEmpty, bad); XCTAssertTrue(g.r.requests.wanted, bad); XCTAssertTrue(g.send(hex("02 01 \(n) 91"), 800, marker: true).isEmpty, bad)
            }
        }
    }

    /// The numbers are found out from the first packet of parameter sets, real ones of a Mac among them, whatever was expected.
    func testDecodingNumberIsRecognised() {
        let real = [hex("40 01 0c 01 ff ff 24 08 00 00 03 00 be 08 00 00 03 00 00 99 04 30 24"), hex("42 01 01 24 08 00 00 03 00 be 08 00 00 03 00 00 99 90 00 3c 04 01 10 b1 00 87 72 29 04 57 3f 89 f8 5f d0 be b1 bd 70 fe ba 08 f5 d4 13 ab ab 0a d5 d5 c1 7a ba ba 0c d5 d5 d4 1b ab ab aa 0e d5 d5 d5 41 fa ba ba aa 04 35 75 75 55 29 b8 60 68 08 04"), hex("44 01 c0 72 f0 5b 24")]
        for guess in [true, false] { for number in Array(0..<65536).filter({ $0 < 300 || $0 % 97 == 0 }).map(Optional.some) + [nil] {
            let f = Feed(self, numbers: .unknown(guess)); _ = f.send(pack(real, number: number)); let n = number.map { [UInt8($0 >> 8), UInt8($0 & 255)] } ?? []
            let u = f.send([0x26, 1] + n + [0x91, 5], marker: true); XCTAssertEqual(u.first?.sets, real, "\(String(describing: number))"); XCTAssertEqual(u.first?.data, hex("00 00 00 04 26 01 91 05"))
        } }
    }

    // MARK: Loss

    func key(_ f: Feed, _ stamp: UInt32) -> [VideoUnit] { f.send(pack(sets, number: nil), stamp) + f.send(hex("26 01 91"), stamp, marker: true) }

    func testReorderLossAndRequests() {
        let f = Feed(self), p = hex("02 01 91"); XCTAssertEqual(key(f, 0).count, 1)
        // Two packets change places: the picture is given as soon as the late one is here.
        XCTAssertTrue(f.packet(rtp(4, 400, marker: true, hex("02 01 11")), place: 4).isEmpty); XCTAssertEqual(f.packet(rtp(3, 400, p), place: 3).count, 1); f.seq = 4
        // A hole: after 20 ms nothing more is given and a key picture is asked for, once.
        _ = f.send(p, 800, marker: true, lost: true); XCTAssertTrue(f.send(p, 1200, marker: true).isEmpty); XCTAssertNil(f.r.requests.due(f.now))
        XCTAssertTrue(f.wait(0.021).isEmpty); XCTAssertEqual(f.r.requests.due(f.now)?.full, false); XCTAssertNil(f.r.requests.due(f.now + 0.69)); XCTAssertEqual(f.r.requests.due(f.now + 0.71)?.full, false)
        XCTAssertEqual(f.r.requests.due(f.now + 1.42)?.full, true); XCTAssertEqual(f.r.requests.due(f.now + 2.13)?.number, 2); f.now += 3
        XCTAssertTrue(f.send(p, 1600, marker: true).isEmpty); let k = key(f, 2000); XCTAssertEqual(k.count, 1); XCTAssertFalse(f.r.requests.wanted); XCTAssertEqual(f.send(p, 2400, marker: true).count, 1)
        // The packet with the sets is lost: the old ones may be wrong. Without a hole they are good.
        _ = f.send(pack(sets, number: nil), 2800, lost: true); _ = f.send(hex("26 01 91"), 2800, marker: true); XCTAssertTrue(f.wait(0.021).isEmpty); XCTAssertTrue(f.r.requests.wanted)
        XCTAssertEqual(f.send(hex("26 01 91"), 3200, marker: true).first?.sets, sets); XCTAssertFalse(f.r.requests.wanted)
        // No marker: the next picture ends it, or a short silence.
        XCTAssertTrue(f.send(p, 3600).isEmpty); XCTAssertEqual(f.send(p, 4000).count, 1); XCTAssertEqual(f.wait(0.06).count, 1)
        // The end of the last picture before a still screen is lost.
        _ = f.send(hex("62 01 81 91"), 4400); XCTAssertTrue(f.wait(0.1).isEmpty); XCTAssertFalse(f.r.requests.wanted); XCTAssertTrue(f.wait(0.11).isEmpty); XCTAssertTrue(f.r.requests.wanted)
        // It was only slow.
        XCTAssertEqual(f.send(hex("62 01 41 22"), 4400, marker: true).count, 1); XCTAssertFalse(f.r.requests.wanted)
        // While a key picture comes in, nothing is asked.
        _ = f.send(p, 4800, marker: true, lost: true); _ = f.send(pack(sets, number: nil), 5200); _ = f.send(hex("62 01 93 91"), 5200); _ = f.wait(0.021); XCTAssertTrue(f.r.requests.wanted); XCTAssertNil(f.r.requests.due(f.now)); XCTAssertNotNil(f.r.requests.due(f.now + 0.2))
        // The decoder: trouble from before the newest key picture is over.
        let g = Feed(self); XCTAssertEqual(key(g, 0).first?.number, 1); XCTAssertEqual(g.send(p, 400, marker: true).first?.number, 2); XCTAssertEqual(key(g, 800).first?.number, 3)
        g.r.decoderFailed(2, g.now); XCTAssertFalse(g.r.requests.wanted); g.r.decoderFailed(3, g.now); XCTAssertTrue(g.r.requests.wanted); XCTAssertTrue(g.send(p, 1200, marker: true).isEmpty); XCTAssertEqual(key(g, 1600).count, 1)
    }

    /// The Mac's own count finds a last picture that was lost whole; a report that overtakes packets does not.
    func testLossBeforeAStillScreen() {
        let f = Feed(self), p = hex("02 01 91"); _ = key(f, 0); func sr(_ n: Int) { f.r.heard(RTCP.Sender(ssrc: 7, middle: 1, stamp: 0, packets: UInt32(n), about: nil), f.now) }
        sr(102); XCTAssertTrue(f.wait(0.3).isEmpty); XCTAssertFalse(f.r.requests.wanted); XCTAssertEqual(f.send(p, 400, marker: true).count, 1); sr(103); _ = f.wait(0.3); XCTAssertFalse(f.r.requests.wanted)
        sr(104); XCTAssertEqual(f.send(p, 800, marker: true).count, 1); _ = f.wait(0.3); XCTAssertFalse(f.r.requests.wanted)
        sr(107); _ = f.wait(0.1); XCTAssertFalse(f.r.requests.wanted); _ = f.wait(0.11); XCTAssertTrue(f.r.requests.wanted)
        f.seq += 3; XCTAssertEqual(key(f, 2000).count, 0); XCTAssertEqual(f.wait(0.02).count, 1); XCTAssertFalse(f.r.requests.wanted); sr(109); _ = f.wait(0.3); XCTAssertFalse(f.r.requests.wanted)
    }

    func testFourStrips() {
        let f = Feed(self, strips: 4); var n = 0, seq = [Int](repeating: 0, count: 4)
        func strip(_ k: Int, _ stamp: UInt32, key: Bool = false, lost: Bool = false) -> [VideoUnit] {
            func one(_ load: [UInt8], _ marker: Bool) -> [VideoUnit] { seq[k] += 1; return lost ? [] : f.packet(rtp(seq[k], stamp, ssrc: 0xFFFF_FFFE &+ UInt32(k), marker: marker, load), place: seq[k]) }
            n += 1; let d = [UInt8(n >> 8), UInt8(n & 255)]
            return (key ? one(pack(sets, number: n), false) : []) + one([key && k == 0 ? 0x28 : 0x02, 1] + d + [0x91, UInt8(k)], true)
        }
        func picture(_ stamp: UInt32, key: Bool = false, lose: Set<Int> = [], order: [Int] = [0, 1, 2, 3]) -> [Int] { order.flatMap { strip($0, stamp, key: key, lost: lose.contains($0)) }.map(\.strip) }
        XCTAssertEqual(picture(0, key: true), [0, 1, 2, 3]); XCTAssertEqual(picture(400), [0, 1, 2, 3]); XCTAssertEqual(picture(800, order: [3, 1, 0, 2]), [0, 1, 2, 3]); XCTAssertFalse(f.r.requests.wanted)
        // One strip lost: the strips before it still go out, nothing after it until the next key picture.
        XCTAssertEqual(picture(1200, lose: [2]), [0, 1]); XCTAssertEqual(picture(1600), []); XCTAssertTrue(f.wait(0.021).isEmpty); XCTAssertTrue(f.r.requests.wanted); XCTAssertEqual(f.r.target, 0xFFFF_FFFE)
        XCTAssertEqual(picture(2000, key: true) + f.wait(0.021).map(\.strip), [0, 1, 2, 3]); XCTAssertFalse(f.r.requests.wanted); XCTAssertEqual(picture(2400), [0, 1, 2, 3])
        // The last strip before a still screen.
        XCTAssertEqual(picture(2800, lose: [3]), [0, 1, 2]); _ = f.wait(0.1); XCTAssertFalse(f.r.requests.wanted); _ = f.wait(0.11); XCTAssertTrue(f.r.requests.wanted)
        XCTAssertEqual(picture(3200, key: true) + f.wait(0.021).map(\.strip), [0, 1, 2, 3]); XCTAssertEqual(picture(3600), [0, 1, 2, 3]); XCTAssertFalse(f.r.requests.wanted)
        // The key picture goes out over the head of one that is late; what comes of that one then is no loss. No strip goes out twice.
        XCTAssertEqual(strip(0, 4000).count, 1); XCTAssertEqual(strip(0, 4800, key: true).map(\.strip), [0]); XCTAssertEqual(strip(1, 4000).count, 0); XCTAssertEqual((1...3).flatMap { strip($0, 4800, key: true) }.map(\.strip), [1, 2, 3])
        XCTAssertEqual(picture(5200), [0, 1, 2, 3]); XCTAssertEqual(picture(5600, key: true), [0, 1, 2, 3]); XCTAssertFalse(f.r.requests.wanted)
        // The clock starts anew under the same keys: a key picture is asked for and begins it, whatever its time is.
        XCTAssertEqual(picture(5600 &- 1_000_000), []); XCTAssertTrue(f.r.requests.wanted); XCTAssertEqual(picture(6000 &- 1_000_000, key: true), [0, 1, 2, 3]); XCTAssertEqual(picture(6400 &- 1_000_000), [0, 1, 2, 3])
        // New sources whose old ones are silent: the lowest that is heard is asked.
        _ = f.wait(0.5); for k in 2..<4 { seq[0] += 1; _ = f.packet(rtp(k, 9_000_000, ssrc: 500 + UInt32(k), marker: true, hex("02 01 00 01 91")), place: k) }; XCTAssertEqual(f.r.target, 502)
    }

    // MARK: Reports

    func testReportVectors() {
        let own: UInt32 = 0x5E1F_0A0B, mac: UInt32 = 0x0BAD_CAFE
        XCTAssertEqual(RTCP.receiver(from: own), hex("80 c9 00 01 5e 1f 0a 0b"))
        XCTAssertEqual(RTCP.receiver(from: own, [.init(ssrc: mac, share: 64, lost: 5, highest: 0x20007, jitter: 9, sender: 0xC3D2_4000, delay: 0x28000)]), hex("81 c9 00 07 5e 1f 0a 0b 0b ad ca fe 40 00 00 05 00 02 00 07 00 00 00 09 c3 d2 40 00 00 02 80 00"))
        XCTAssertEqual(RTCP.receiver(from: own, [.init(ssrc: mac, lost: -1, highest: 7)]), hex("81 c9 00 07 5e 1f 0a 0b 0b ad ca fe 00 ff ff ff 00 00 00 07 00 00 00 00 00 00 00 00 00 00 00 00"))
        XCTAssertEqual(RTCP.name(from: own, "viewer-1"), hex("81 ca 00 04 5e 1f 0a 0b 01 08 76 69 65 77 65 72 2d 31 00 00")); XCTAssertEqual(RTCP.name(from: own, "viewer"), hex("81 ca 00 04 5e 1f 0a 0b 01 06 76 69 65 77 65 72 00 00 00 00"))
        XCTAssertEqual(RTCP.pictureLost(from: own, about: mac), hex("81 ce 00 02 5e 1f 0a 0b 0b ad ca fe")); XCTAssertEqual(RTCP.keyPicture(from: own, about: mac, number: 7), hex("84 ce 00 04 5e 1f 0a 0b 00 00 00 00 0b ad ca fe 07 00 00 00"))
        let sr = hex("80 c8 00 06 0b ad ca fe e5 a1 c3 d2 40 00 00 00 00 01 5f 90 00 00 03 e8 00 10 c8 e0")
        let s = sr.withUnsafeBytes { RTCP.senders($0) }?.first; XCTAssertEqual(s?.ssrc, mac); XCTAssertEqual(s?.middle, 0xC3D2_4000); XCTAssertEqual(s?.stamp, 90_000); XCTAssertEqual(s?.packets, 1000); XCTAssertNil(s?.about)
        for n in 1..<sr.count { XCTAssertNil(Array(sr[..<n]).withUnsafeBytes { RTCP.senders($0) }) }
        // The same numbers out of packets: 5 lost in all, a quarter since the last report, one packet of it all twice as late.
        var r = RTPReceiver(strips: 0, clock: 24_000), out: [VideoUnit] = []
        func take(_ p: Int, _ now: Double) { rtp(p & 0xFFFF, UInt32(p), ssrc: mac).withUnsafeBytes { r.take($0, place: UInt64(p), now: now, into: &out) } }
        for p in 0x1FFF0...0x1FFFB where ![0x1FFF3, 0x1FFF4].contains(p) { take(p, 1) }; r.heard(s!, 2.5); XCTAssertEqual(r.blocks(3).first?.lost, 2)
        for p in 0x1FFFC...0x20007 where ![0x1FFFD, 0x20001, 0x20002].contains(p) { take(p, 4) }
        let b = r.blocks(5); XCTAssertEqual(b.first?.share, 64); XCTAssertEqual(b.first?.lost, 5); XCTAssertEqual(b.first?.highest, 0x20007); XCTAssertEqual(b.first?.sender, 0xC3D2_4000); XCTAssertEqual(b.first?.delay, 0x28000); XCTAssertTrue(r.blocks(6).isEmpty)
    }

    // MARK: The offer

    func unzip(_ b: [UInt8]) -> [UInt8] { var o = [UInt8](repeating: 0, count: 200_000), n = UInt(o.count); XCTAssertEqual(uncompress(&o, &n, b, UInt(b.count)), 0); return Array(o[..<Int(n)]) }

    func testOfferVectors() throws {
        // Section 34.7: the layout, with texts in place of proposals
        let k = [run(0x20, 46), run(0x50, 46), run(0x80, 46), run(0xB0, 46)], a = Array("AUDIO".utf8), v = Array("VIDEO-1".utf8)
        XCTAssertEqual(MediaOffer.message(version: 2, options: 0x0700_0000, id: run(0, 16), keys: k, sound: a, picture: v), hex("1c 00 00 e4 00 02 07 00 00 00 00 05 00 07 00 00 00 00 00 00") + run(0, 16) + k[0] + k[1] + a + k[2] + k[3] + v)
        let real = MediaOffer.message(version: 3, options: 5, id: run(0, 16), keys: k, sound: [UInt8](repeating: 1, count: 436), picture: [UInt8](repeating: 1, count: 560))
        XCTAssertEqual(Array(real[..<20]), hex("1c 00 04 bc 00 03 00 00 00 05 01 b4 02 30 00 00 00 00 00 00")); XCTAssertEqual(real.count, 1216)
        // Our own proposals out of counted "random" numbers
        var next: UInt8 = 0; let o = try MediaOffer(strips: 4, fullColour: true, limit: 60_000_000, sources: nil) { n in (0..<n).map { _ in next &+= 1; return next } }
        XCTAssertEqual(o.sources, .init(sound: 0x0102_0304, picture: 0x0506_0708))
        let rates = "4a 0b 08 00 10 80 8e ce 1c 18 80 80 10 4a 0b 08 00 10 80 da c4 09 18 80 80 06 4a 0a 08 00 10 80 b4 89 13 18 80 60 4a 0b 08 00 10 80 9b ee 02 18 80 80 08 4a 0b 08 00 10 80 c2 d7 2f 18 80 80 40 4a 0b 08 00 10 c0 d1 e1 23 18 80 80 20"
        let sound = hex("08 01 10 01 1a 10 08 84 86 88 08 10 00 18 00 20 ff 3c 28 00 30 00" + rates), picture = hex("08 01 10 01 2a 30 08 88 8e 98 28 10 00 1a 1c 08 64 12 0a 08 01 10 01 18 c3 87 03 20 00 12 0a 08 01 10 02 18 c3 87 03 20 00 20 0e 30 04 38 01 40 ff 01 48 01 60 01" + rates)
        XCTAssertEqual(sound.count, 99); XCTAssertEqual(picture.count, 131)
        let m = o.message, A = Int(m[10]) << 8 | Int(m[11]), P = Int(m[12]) << 8 | Int(m[13]); XCTAssertEqual(m.count, 220 + A + P); XCTAssertEqual(Int(m[2]) << 8 | Int(m[3]), m.count - 4)
        for (at, n, mode, want, call) in [(128, A, 8, sound, "090A0B0C-0D0E-4F10-9112-131415161718"), (220 + A, P, 7, picture, "191A1B1C-1D1E-4F20-A122-232425262728")] {
            let d = try XCTUnwrap(try PropertyListSerialization.propertyList(from: Data(m[at..<at + n]), format: nil) as? [String: Any]); XCTAssertEqual(d.count, 3)
            XCTAssertEqual(d["avcMediaStreamNegotiatorMode"] as? Int, mode); XCTAssertEqual(d["avcMediaStreamOptionCallID"] as? String, call); XCTAssertEqual(unzip(Array(try XCTUnwrap(d["avcMediaStreamNegotiatorMediaBlob"] as? Data))), want)
        }
        XCTAssertEqual(Array(m[36..<82]), o.soundUp); XCTAssertEqual(Array(m[82..<128]), o.soundDown); XCTAssertEqual(Array(m[(128 + A)..<(174 + A)]), o.pictureUp); XCTAssertEqual(Array(m[(174 + A)..<(220 + A)]), o.pictureDown)
        // One strip and 4:2:0 change just these fields.
        let small = MediaOffer.picture(1, strips: 1, fullColour: false, 20_000_000).b;
        XCTAssertFalse(small.contains(0xFF)); XCTAssertNotNil(Data(small).range(of: Data(hex("20 0e 30 01 38 01 48 01 60 01"))))
        // Real randomness: all secrets differ, nothing repeats; the identifiers can be kept.
        let x = try MediaOffer(), y = try MediaOffer(sources: x.sources); XCTAssertEqual(x.sources, y.sources); XCTAssertEqual(Set([x.soundUp, x.soundDown, x.pictureUp, x.pictureDown, y.soundUp, y.soundDown, y.pictureUp, y.pictureDown]).count, 8)
        XCTAssertThrowsError(try MediaOffer(strips: 4, fullColour: true, limit: 1, sources: nil) { [UInt8](repeating: 0, count: $0) }); XCTAssertThrowsError(try MediaOffer(strips: 2))
        for n in [0, 1, 14, 65535, 65536, 150_000] { let d = (0..<n).map { UInt8(truncatingIfNeeded: $0 &* 7) }; XCTAssertEqual(unzip(zlibStored(d)), d) }
        for n in [0, 14, 15, 255, 256, 5000] { let d = try PropertyListSerialization.propertyList(from: Data(BinaryPlist.write([("a", .data(run(0, n))), ("b", .text(String(repeating: "x", count: n)))])), format: nil) as? [String: Any]; XCTAssertEqual(d?["a"] as? Data, Data(run(0, n))); XCTAssertEqual((d?["b"] as? String)?.count, n) }
    }

    func testNotices() throws {
        let s24 = hex("00 24 00 01 00 01 00 00 00 00 17 0c 00 00 00 01 17 0d 00 00 00 01") + [UInt8](repeating: 0, count: 16), s25 = hex("00 1e 00 02 00 02 00 00 00 01 00 05 00 07 00 00 00 00 00 00") + Array("AUDIOVIDEO-1".utf8)
        XCTAssertEqual(try MediaNotice(s24), .ready(sound: 5900, picture: 5901, second: nil, flags: 1)); XCTAssertEqual(try MediaNotice(s25), .accepted(sound: 5, picture: 7))
        XCTAssertEqual(try MediaNotice(hex("00 0e 00 03 00 01") + [UInt8](repeating: 0, count: 10)), .refused(.offer(3, 1))); XCTAssertEqual(try MediaNotice(hex("00 0e 00 01 00 01") + [UInt8](repeating: 0, count: 10)), .refused(.inUse))
        for (at, by) in [(1, 1), (1, -1), (11, 1), (13, -1), (13, 1)] { var b = s25; b[at] = UInt8(Int(b[at]) + by); XCTAssertThrowsError(try MediaNotice(b)) }
        for n in 0..<s25.count { XCTAssertThrowsError(try MediaNotice(Array(s25[..<n]))) }
        var d = Dice(s: 9); for i in 0..<20_000 { var b = i % 2 == 0 ? s24 : s25; for _ in 0..<3 { b[Int.random(in: 2..<b.count, using: &d)] = UInt8.random(in: 0...255, using: &d) }; _ = try? MediaNotice(b) }
    }

    // MARK: A whole stream

    /// A Mac's sending side: packets out of units, one source for each strip, protected; and the ear for our requests.
    final class Sender {
        let srtp: SRTP, ear: SRTP, strips: Int, numbers: Bool, room: Int, base: UInt32; var strict = true, place: [Int], plain = false, number = 0, sent = [UInt32](repeating: 0, count: 8), asked = 0
        init(down: [UInt8], up: [UInt8], strips: Int, numbers: Bool, room: Int = 1330, base: UInt32 = 0x1234_5678, from: Int = 65_400) throws { srtp = try SRTP(down); ear = try SRTP(up); self.strips = strips; self.numbers = numbers; self.room = room; self.base = base; place = Array(repeating: from, count: strips) }
        func packet(_ k: Int, _ stamp: UInt32, _ marker: Bool, _ load: [UInt8]) -> [UInt8] {
            var o = Out([0x90, marker ? 0xE4 : 0x64]); o.be16(place[k]); for v in [stamp, base &+ UInt32(k)] { o.be16(Int(v >> 16)); o.be16(Int(v & 0xFFFF)) }
            o.raw([0x93, 0x01, 0, 1, 1, 2, 3, 4]); o.raw(load); defer { place[k] += 1; sent[k] += 1 }; return plain ? o.b : srtp.seal(o.b, round: UInt32(place[k] >> 16))!
        }
        func send(_ units: [[UInt8]], sets: [[UInt8]], strip k: Int, stamp: UInt32) -> [[UInt8]] {
            number += 1; let n = numbers ? [UInt8(number >> 8 & 255), UInt8(number & 255)] : []; var o: [[UInt8]] = []
            if !sets.isEmpty { o.append(packet(k, stamp, false, [0x60, 1] + n + sets.flatMap { [UInt8($0.count >> 8), UInt8($0.count & 255)] + $0 })) }
            for (i, u) in units.enumerated() {
                let last = i == units.count - 1; if u.count + 2 <= room { o.append(packet(k, stamp, last, Array(u[..<2]) + n + u[2...])); continue }
                var at = 2; while at < u.count {
                    let to = min(u.count, at + room), f = u[0] >> 1 & 63 | (at == 2 ? 0x80 : 0) | (to == u.count ? 0x40 : 0)
                    o.append(packet(k, stamp, last && to == u.count, [u[0] & 0x81 | 49 << 1, u[1], f] + n + u[at..<to])); at = to
                }
            }
            return o
        }
        func report(_ t: UInt32) -> [UInt8] { var o = Out(); for v in [base, t, 0, 0, sent[0], 0] { o.be16(Int(v >> 16)); o.be16(Int(v & 0xFFFF)) }; return srtp.sealReport([0x80, 200, 0, 6] + o.b)! }
        /// Does this datagram ask for a key picture of our first source, in either form?
        func asks(_ d: [UInt8]) -> Bool {
            var d = d; guard let n = d.withUnsafeMutableBytes({ ear.openReport($0) }) else { if strict { XCTFail("report") }; return false }
            var at = 0, yes = false; while at + 4 <= n { let l = 4 + 4 * (Int(d[at + 2]) << 8 | Int(d[at + 3])); if d[at + 1] == 206 { let p = d[at] & 31 == 1 ? at + 8 : at + 12; XCTAssertEqual(d[p..<p + 4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }, base); yes = true }; at += l }
            XCTAssertEqual(at, n); if yes { asked += 1 }; return yes
        }
    }

    /// A moving picture with one-pixel lines in full colour, which 4:2:0 cannot keep.
    static func paint(_ b: CVPixelBuffer, _ t: Int, row0: Int) {
        CVPixelBufferLockBaseAddress(b, []); defer { CVPixelBufferUnlockBaseAddress(b, []) }
        let w = CVPixelBufferGetWidth(b), h = CVPixelBufferGetHeight(b), y = CVPixelBufferGetBaseAddressOfPlane(b, 0)!.assumingMemoryBound(to: UInt8.self), c = CVPixelBufferGetBaseAddressOfPlane(b, 1)!.assumingMemoryBound(to: UInt8.self)
        let ys = CVPixelBufferGetBytesPerRowOfPlane(b, 0), cs = CVPixelBufferGetBytesPerRowOfPlane(b, 1), full = CVPixelBufferGetHeightOfPlane(b, 1) == h
        for r in 0..<h { let v = r + row0; for x in 0..<w {
            let inside = (x + w - t * 5 % w) % w < 80 && (v + 400 - t * 3 % 400) % 400 < 90
            let noisy = x >= 700 && x < 1100, noise = UInt8(truncatingIfNeeded: ((x &* 73_856_093) ^ (v &* 19_349_663) ^ (t &* 83_492_791)) &* 2_654_435_761 >> 24)      // new in every picture: heavy, and a stale one is far off
            y[r * ys + x] = noisy ? 100 + noise / 4 : inside ? UInt8((x ^ v) & 7) * 8 + 90 : UInt8((x + v + t) / 4 & 127) + 60
            if full { c[r * cs + x * 2] = inside && x & 1 == 0 ? 170 : 110; c[r * cs + x * 2 + 1] = inside && x & 1 == 0 ? 90 : 150 }
            else if r & 1 == 0, x & 1 == 0 { c[r / 2 * cs + x] = inside ? 140 : 110; c[r / 2 * cs + x + 1] = inside ? 120 : 150 }
        } }
    }
    static func buffer(_ w: Int, _ h: Int, _ f: OSType) -> CVPixelBuffer { var b: CVPixelBuffer?; CVPixelBufferCreate(nil, w, h, f, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &b); return b! }

    /// Mean square difference of a plane.
    static func far(_ a: CVPixelBuffer, _ b: CVPixelBuffer, _ plane: Int) -> Double {
        for x in [a, b] { CVPixelBufferLockBaseAddress(x, .readOnly) }; defer { for x in [a, b] { CVPixelBufferUnlockBaseAddress(x, .readOnly) } }
        let w = CVPixelBufferGetWidthOfPlane(a, plane) * (plane == 0 ? 1 : 2), h = CVPixelBufferGetHeightOfPlane(a, plane); guard h == CVPixelBufferGetHeightOfPlane(b, plane) else { return .infinity }
        let p = CVPixelBufferGetBaseAddressOfPlane(a, plane)!.assumingMemoryBound(to: UInt8.self), q = CVPixelBufferGetBaseAddressOfPlane(b, plane)!.assumingMemoryBound(to: UInt8.self), s = CVPixelBufferGetBytesPerRowOfPlane(a, plane), t = CVPixelBufferGetBytesPerRowOfPlane(b, plane)
        var sum = 0; for r in 0..<h { for x in 0..<w { let d = Int(p[r * s + x]) - Int(q[r * t + x]); sum += d * d } }; return Double(sum) / Double(w * h)
    }

    /// chroma_format_idc of an SPS: 1 = 4:2:0, 3 = 4:4:4.
    static func chroma(_ sps: [UInt8]) -> Int {
        var b: [UInt8] = [], z = 0; for v in sps { if z >= 2, v == 3 { z = 0; continue }; z = v == 0 ? z + 1 : 0; b.append(v) }
        guard b.count > 16, b[2] >> 1 & 7 == 0 else { return -1 }; var at = (2 + 1 + 12) * 8
        func bit() -> Int { defer { at += 1 }; return at / 8 < b.count ? Int(b[at / 8] >> (7 - at % 8) & 1) : 0 }
        func ue() -> Int { var n = 0; while bit() == 0, n < 32 { n += 1 }; var v = 0; for _ in 0..<n { v = v << 1 | bit() }; return (1 << n) - 1 + v }
        _ = ue(); return ue()
    }

    final class Encoder {
        let session: VTCompressionSession, full: Bool
        init?(_ w: Int, _ h: Int, full: Bool) {
            var s: VTCompressionSession?; guard VTCompressionSessionCreate(allocator: nil, width: Int32(w), height: Int32(h), codecType: kCMVideoCodecType_HEVC, encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s) == noErr, let s else { return nil }
            session = s; self.full = full
            if full { guard VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: "HEVC_Main444_AutoLevel" as CFString) == noErr else { return nil } }
            for (k, v) in [(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue as CFTypeRef), (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse), (kVTCompressionPropertyKey_MaxKeyFrameInterval, 100_000 as CFNumber), (kVTCompressionPropertyKey_Quality, 0.85 as CFNumber)] { VTSessionSetProperty(s, key: k, value: v) }
        }
        func encode(_ b: CVPixelBuffer, _ n: Int, key: Bool) -> (units: [[UInt8]], sets: [[UInt8]])? {
            var out: CMSampleBuffer?, status = noErr; let lock = NSLock()      // CompleteFrames waits for the handler, but ThreadSanitizer cannot see that
            guard VTCompressionSessionEncodeFrame(session, imageBuffer: b, presentationTimeStamp: CMTime(value: CMTimeValue(n), timescale: 240), duration: .invalid, frameProperties: key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil, infoFlagsOut: nil, outputHandler: { s, _, o in lock.withLock { status = s; out = o } }) == noErr,
                  VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid) == noErr, let out = lock.withLock({ status == noErr ? out : nil }), let block = CMSampleBufferGetDataBuffer(out), let f = CMSampleBufferGetFormatDescription(out) else { return nil }
            var d = [UInt8](repeating: 0, count: CMBlockBufferGetDataLength(block)); CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: d.count, destination: &d)
            var units: [[UInt8]] = [], at = 0; while at + 4 <= d.count { let n = d[at..<at + 4].reduce(0) { $0 << 8 | Int($1) }; units.append(Array(d[(at + 4)..<(at + 4 + n)])); at += 4 + n }
            var sets: [[UInt8]] = []; if units.contains(where: { 16...23 ~= $0[0] >> 1 & 63 }) { for i in 0..<3 { var p: UnsafePointer<UInt8>?, n = 0; CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(f, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &n, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil); sets.append(Array(UnsafeBufferPointer(start: p, count: n))) } }
            return (units, sets)
        }
        deinit { VTCompressionSessionInvalidate(session) }
    }

    final class Decoder {
        var session: VTDecompressionSession?, format: CMVideoFormatDescription?, sets: [[UInt8]] = [], made = 0; let pixels: OSType
        init(_ p: OSType) { pixels = p }
        func decode(_ u: VideoUnit) -> CVPixelBuffer? {
            if u.key, u.sets != sets {
                format = nil
                let flat = u.sets.flatMap { $0 }; flat.withUnsafeBufferPointer { p in var at = 0; let ps = u.sets.map { s in defer { at += s.count }; return p.baseAddress! + at }; CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: ps.count, parameterSetPointers: ps, parameterSetSizes: u.sets.map(\.count), nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format) }
                guard let format else { return nil }; sets = u.sets
                if session == nil || !VTDecompressionSessionCanAcceptFormatDescription(session!, formatDescription: format) { session = nil; made += 1; VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil, imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey: pixels] as CFDictionary, outputCallback: nil, decompressionSessionOut: &session) }
            }
            guard let session, let format else { return nil }; var block: CMBlockBuffer?, sample: CMSampleBuffer?, n = u.data.count
            CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: n, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: n, flags: 0, blockBufferOut: &block)
            CMBlockBufferReplaceDataBytes(with: u.data, blockBuffer: block!, offsetIntoDestination: 0, dataLength: n)
            CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &n, sampleBufferOut: &sample)
            var got: CVPixelBuffer?, bad = noErr
            let s = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample!, flags: [], infoFlagsOut: nil, outputHandler: { st, _, image, _, _ in bad = st; got = image }); VTDecompressionSessionWaitForAsynchronousFrames(session)
            return s == noErr && bad == noErr ? got : nil
        }
    }

    /// Pictures → VideoToolbox → packets → SRTP → a network that loses, repeats and mixes them → our receiver → VideoToolbox → compared.
    func stream(strips: Int, numbers: Bool, loss: Double, pictures: Int, seed: UInt64) throws {
        let w = 1280, h = 720 / strips / 16 * 16, yuv444 = kCVPixelFormatType_444YpCbCr8BiPlanarFullRange, yuv420 = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        var full = true, e = Encoder(w, h, full: true); let probe = Self.buffer(w, h, yuv444); Self.paint(probe, 0, row0: 0)
        if let s = e?.encode(probe, 0, key: true)?.sets, s.count == 3, Self.chroma(s[1]) == 3 { e = Encoder(w, h, full: true) } else { full = false; e = Encoder(w, h, full: false) }
        guard let e else { throw XCTSkip("no HEVC encoder on this machine") }
        let kind = full ? yuv444 : yuv420, offer = try MediaOffer(strips: strips), mac = try Sender(down: offer.pictureDown, up: offer.pictureUp, strips: strips, numbers: numbers), flow = try MediaFlow.picture(offer), decoder = Decoder(kind)
        var d = Dice(s: seed), wire: [(at: Double, n: Int, bytes: [UInt8])] = [], n = 0, source: [UInt32: [CVPixelBuffer]] = [:], keyAt: Double? = 0, shown = 0, whole = 0, worst = 0.0, worstColour = 0.0, sent = 0, gone = 0, delays: [Double] = [], bytes = 0, still = 0.0, lastShown = 0.0
        func network(_ b: [UInt8], _ t: Double) {
            sent += 1; bytes += b.count; if Double.random(in: 0..<1, using: &d) < loss { gone += 1; return }
            let late = loss > 0 && Int.random(in: 0..<50, using: &d) == 0 ? Double.random(in: 0...0.008, using: &d) : 0
            n += 1; wire.append((t + 0.002 + late, n, b)); if loss > 0, Int.random(in: 0..<100, using: &d) == 0 { n += 1; wire.append((t + 0.004, n, b)) }
        }
        func show(_ us: [VideoUnit], _ now: Double) {
            for u in us {
                guard let p = decoder.decode(u) else { XCTFail("the decoder refused unit \(u.number)"); flow.decoderFailed(u.number, now: now); continue }
                XCTAssertEqual(CVPixelBufferGetPixelFormatType(p), kind); shown += 1
                guard let want = source[u.stamp]?[u.strip] else { XCTFail("which picture?"); continue }
                worst = max(worst, Self.far(p, want, 0)); worstColour = max(worstColour, Self.far(p, want, 1)); if u.last { whole += 1; still = max(still, now - lastShown); lastShown = now; delays.append(now - Double(u.stamp) / 24_000) }
            }
        }
        var now = 0.0, asked: [Double] = []
        for f in 0..<pictures {
            let start = Double(f) / 60, stamp = UInt32(f * 400), key = keyAt.map { $0 <= start } ?? false; if key { keyAt = nil }
            source[stamp] = try (0..<strips).map { k in
                let b = Self.buffer(w, h, kind); Self.paint(b, f, row0: k * h); let c = try XCTUnwrap(e.encode(b, f * strips + k, key: key && k == 0))
                XCTAssertEqual(!c.sets.isEmpty, key && k == 0)
                for (i, p) in mac.send(c.units, sets: c.sets, strip: k, stamp: stamp).enumerated() { network(p, start + Double(k) * 0.0005 + Double(i) * 0.00001) }
                return b
            }
            source[stamp &- 40_000] = nil; if f % 60 == 30 { network(mac.report(stamp), start + 0.003) }
            wire.sort { ($0.at, $0.n) < ($1.at, $1.n) }
            while now < start + 1.0 / 60 {
                now += 0.001
                while let p = wire.first, p.at <= now { wire.removeFirst(); var b = p.bytes; show(b.withUnsafeMutableBytes { flow.receive($0, now: now) }, now) }
                let t = flow.tick(now: now); show(t.units, now)
                for s in t.send where mac.asks(s) { asked.append(now); if Double.random(in: 0..<1, using: &d) >= loss, keyAt == nil { keyAt = now + 0.04 } }
            }
        }
        for (a, b) in zip(asked, asked.dropFirst()) { XCTAssertGreaterThanOrEqual(b - a, 0.2499) }
        let s = flow.statistics, db = { (v: Double) in 10 * log10(255 * 255 / max(v, 1e-9)) }; delays.sort()
        print(String(format: "MEDIA stream %@ encode, %d strip(s)%@, %.2f%% loss: %d packets (%d lost, %.0f kB a picture), %d of %d pictures shown, %d keys, %d requests, worst PSNR luma %.1f dB chroma %.1f dB, delay median %.1f ms max %.1f ms, longest still %.0f ms, decoders made %d", full ? "4:4:4" : "4:2:0 (no 4:4:4 encoder)", strips, numbers ? " with numbers" : "", loss * 100, sent, gone, Double(bytes) / Double(pictures) / 1000, whole, pictures, s.keys, asked.count, db(worst), db(worstColour), (delays.isEmpty ? 0 : delays[delays.count / 2]) * 1000, (delays.last ?? 0) * 1000, still * 1000, decoder.made))
        XCTAssertLessThan(worst, 4); XCTAssertLessThan(worstColour, 4); XCTAssertEqual(decoder.made, 1); XCTAssertGreaterThanOrEqual(shown, s.pictures * strips); XCTAssertEqual(whole, s.pictures)
        if loss == 0 { XCTAssertEqual(whole, pictures); XCTAssertEqual(asked.count, 0); XCTAssertEqual(s.lost, 0); XCTAssertLessThan(delays.last ?? 1, 0.02) } else { XCTAssertGreaterThan(whole, pictures / 5); XCTAssertGreaterThan(asked.count, 0); XCTAssertLessThan(delays.last ?? 1, 0.06) }
    }
    func testStreamClean() throws { try stream(strips: 1, numbers: false, loss: 0, pictures: 120, seed: 1) }
    func testStreamOneStripWithNumbers() throws { try stream(strips: 1, numbers: true, loss: 0.0003, pictures: 300, seed: 2) }
    func testStreamLossy() throws { try stream(strips: 1, numbers: false, loss: 0.001, pictures: 300, seed: 3) }
    func testStreamFourStrips() throws { try stream(strips: 4, numbers: true, loss: 0, pictures: 90, seed: 4) }
    func testStreamFourStripsLossy() throws { try stream(strips: 4, numbers: true, loss: 0.001, pictures: 300, seed: 5) }

    /// Without a codec: many seeds, and the one rule that counts. What is given out needs nothing that was not given out.
    func testNothingBrokenIsEverGiven() throws {
        for seed in 0..<160 {
            var d = Dice(s: UInt64(seed)); let strips = seed % 2 == 0 ? 1 : 4, loss = [0.0, 0.002, 0.02, 0.15][seed / 2 % 4], offer = try MediaOffer(strips: strips), mac = try Sender(down: offer.pictureDown, up: offer.pictureUp, strips: strips, numbers: strips == 4, room: 60, base: seed % 3 == 0 ? 0xFFFF_FFFE : 77), flow = try MediaFlow.picture(offer)
            var wire: [(at: Double, b: [UInt8])] = [], now = 0.0, keyAt: Double? = 0, serial = 0, last = -1, given = 0, asked = 0, bytes: [Int: [UInt8]] = [:]
            func check(_ us: [VideoUnit]) {
                for u in us {
                    let n = u.data[6..<10].reduce(0) { $0 << 8 | Int($1) } & 0x7FFF_FFFF; given += 1
                    if u.key { XCTAssertGreaterThan(n, last); XCTAssertEqual(u.strip, 0); XCTAssertEqual(u.sets, self.sets) } else { XCTAssertEqual(n, last + 1, "seed \(seed)") }
                    XCTAssertTrue(u.data == bytes[n], "seed \(seed)"); XCTAssertEqual(u.strip, n % strips); last = n
                }
            }
            let quiet = 400; for f in 0..<660 {
                let start = Double(f) / 60, key = keyAt.map { $0 <= start } ?? false; if key { keyAt = nil }
                if f < quiet || key || f > 640 { for k in 0..<strips {
                    let isKey = key && k == 0, body = (0..<Int.random(in: 0...900, using: &d)).map { _ in UInt8.random(in: 0...255, using: &d) }, unit: [UInt8] = [isKey ? 0x28 : 0x02, 1, UInt8(serial >> 24) | 0x80, UInt8(serial >> 16 & 255), UInt8(serial >> 8 & 255), UInt8(serial & 255)] + body
                    bytes[serial] = [0, 0, UInt8(unit.count >> 8), UInt8(unit.count & 255)] + unit; serial += 1
                    for p in mac.send([unit], sets: key ? sets : [], strip: k, stamp: UInt32(truncatingIfNeeded: 4_294_900_000 + f * 400)) where Double.random(in: 0..<1, using: &d) >= loss { for _ in 0..<(Int.random(in: 0..<50, using: &d) == 0 ? 2 : 1) { wire.append((start + 0.001 + (loss > 0 && Int.random(in: 0..<20, using: &d) == 0 ? Double.random(in: 0...0.03, using: &d) : 0), p)) } }
                } }
                if f % 60 == 0 { wire.append((start + 0.01, mac.report(0))) }
                let order = wire.enumerated().sorted { ($0.element.at, $0.offset) < ($1.element.at, $1.offset) }.map(\.element); wire = order
                while now < start + 1.0 / 60 {
                    now += 0.002; while let p = wire.first, p.at <= now { wire.removeFirst(); var b = p.b; check(b.withUnsafeMutableBytes { flow.receive($0, now: now) }) }
                    let t = flow.tick(now: now); check(t.units); for s in t.send where mac.asks(s) { asked += 1; if keyAt == nil { keyAt = now + 0.05 } }
                }
                // Before the still screen ends the last picture has to be there, whatever was lost.
                if f == 639, loss < 0.1 { XCTAssertEqual(last, serial - 1, "seed \(seed): stuck on an old picture") }
            }
            XCTAssertGreaterThan(given, loss > 0.1 ? 3 : 40, "seed \(seed)"); if loss == 0 { XCTAssertEqual(given, serial); XCTAssertEqual(asked, 0) }
        }
    }

    // MARK: Hostile input and speed

    func testFuzz() throws {
        var d = Dice(s: 77); func bytes(_ n: Int) -> [UInt8] { (0..<n).map { _ in UInt8.random(in: 0...255, using: &d) } }
        let offer = try MediaOffer(strips: 4), flow = try MediaFlow.picture(offer), mac = try Sender(down: offer.pictureDown, up: offer.pictureUp, strips: 4, numbers: true)
        let good = (0..<40).flatMap { i in mac.send([[i % 10 == 0 ? 0x28 : 2, 1, 0x91] + bytes(3000)], sets: i % 10 == 0 ? sets : [], strip: i % 4, stamp: UInt32(i / 4 * 400)) } + [mac.report(1)]
        for i in 0..<100_000 {
            var b = i % 3 == 0 ? bytes(Int.random(in: 0...1500, using: &d)) : good[Int.random(in: 0..<good.count, using: &d)]
            if i % 3 != 0 { for _ in 0..<Int.random(in: 1...4, using: &d) { b[Int.random(in: 0..<b.count, using: &d)] ^= UInt8.random(in: 1...255, using: &d) }; if i % 7 == 0 { b.removeLast(Int.random(in: 0..<b.count, using: &d)) } }
            let units = b.withUnsafeMutableBytes { flow.receive($0, now: Double(i) / 1000) }; XCTAssertTrue(units.isEmpty); _ = flow.tick(now: Double(i) / 1000)
        }
        // A Mac that is itself hostile: the tag is right, the content is not. Straight into the parsers, one and four strips.
        for strips in [1, 4, 8, 0] {
            var r = RTPReceiver(strips: strips, clock: 24_000), out: [VideoUnit] = [], place = 100, most = 0, given = 0, stamp: UInt32 = 0
            let types: [UInt8] = [0x02, 0x28, 0x60, 0x62, 0x62, 0x62, 0x40, 0x42, 0x44, 0x64, 0x4E]
            for i in 0..<100_000 {
                let now = Double(i) / 3000; if Int.random(in: 0..<4, using: &d) == 0 { stamp &+= 400 }; if Int.random(in: 0..<500, using: &d) == 0 { stamp = .random(in: 0...UInt32.max, using: &d) }
                var load = [types.randomElement(using: &d)!, 1] + bytes([0, 1, 3, 40, 1400].randomElement(using: &d)!)
                if load[0] == 0x60, load.count > 40 { load = pack(sets, number: i % 2 == 0 ? i & 0xFFFF : nil) }; if load[0] == 0x62, load.count > 5 { load[2] = [0x93, 0x13, 0x13, 0x13, 0x53, 0x81, 0x01, 0x41, 0xB0].randomElement(using: &d)! }
                var b = rtp(place & 0xFFFF, stamp, ssrc: UInt32.random(in: 0...(i % 50 == 0 ? .max : 4), using: &d), marker: Int.random(in: 0..<5, using: &d) == 0, load); if Int.random(in: 0..<10, using: &d) == 0 { b[0] = .random(in: 0x80...0xBF, using: &d) }
                place += [1, 1, 1, 1, 2, 3, -5, 300].randomElement(using: &d)!; place = max(place, 0)
                b.withUnsafeBytes { r.take($0, place: UInt64(place), now: now, into: &out) }; if i % 10 == 0 { r.tick(now, into: &out); _ = r.requests.due(now); _ = r.blocks(now); _ = r.pause; _ = r.target }
                if i % 100 == 0 { r.heard(.init(ssrc: UInt32(i / 100 % 5), middle: 0, stamp: 0, packets: .random(in: 0...UInt32.max, using: &d), about: nil), now) }
                for u in out { given += 1; var at = 0; while at + 4 <= u.data.count { at += 4 + u.data[at..<at + 4].reduce(0) { $0 << 8 | Int($1) } }; XCTAssertEqual(at, u.data.count); XCTAssertEqual(u.sets.isEmpty, !u.key) }
                out = []; if i % 50 == 0 { most = max(most, r.stored) }
            }
            print("MEDIA hostile, \(strips) strip(s): \(given) units given, at most \(most / 1024) kB held"); XCTAssertLessThan(most, 60 << 20)
            // Good packets, one in a hundred bent, lost, late or of another picture: deep into every state.
            let mac = try Sender(down: offer.pictureDown, up: offer.pictureUp, strips: max(1, strips), numbers: strips != 1, room: 300, from: place + 5000); mac.plain = true; r = RTPReceiver(strips: strips, clock: 24_000); var given2 = 0, back: [(Int, [UInt8])] = []
            for f in 0..<12_000 {
                let k = f % max(1, strips), key = k == 0 && Int.random(in: 0..<20, using: &d) == 0, first = mac.place[k], now = 200 + Double(f) / 400
                var ps = Array(mac.send((0..<Int.random(in: 1...3, using: &d)).map { [key ? 0x28 : 2, 1, $0 == 0 ? 0x91 : 0x11] + bytes(Int.random(in: 0...900, using: &d)) }, sets: key ? sets : [], strip: k, stamp: UInt32(f / max(1, strips) * 400)).enumerated()).map { (first + $0.offset, $0.element) }
                for i in ps.indices { switch Int.random(in: 0..<300, using: &d) { case 0: ps[i].1[Int.random(in: 0..<ps[i].1.count, using: &d)] ^= 1 << UInt8.random(in: 0..<8, using: &d); case 1: ps[i].1.removeLast(Int.random(in: 1...ps[i].1.count, using: &d)); case 2: back.append(ps[i]); ps[i].1 = []; case 3: ps.swapAt(i, 0); default: break } }
                if back.count > 3 { ps += back; back = [] }
                for (at, b) in ps { b.withUnsafeBytes { r.take($0, place: UInt64(at), now: now, into: &out) } }
                r.tick(now, into: &out); _ = r.requests.due(now); most = max(most, r.stored)
                for u in out { given2 += 1; var at = 0; while at + 4 <= u.data.count { at += 4 + u.data[at..<at + 4].reduce(0) { $0 << 8 | Int($1) } }; XCTAssertEqual(at, u.data.count); XCTAssertEqual(u.sets.isEmpty, !u.key) }; out = []
            }
            print("MEDIA bent packets, \(strips) strip(s): \(given2) units of 12000 given, at most \(most / 1024) kB held"); if strips > 0 { XCTAssertGreaterThan(given2, 2000) }
            // One unit that never ends.
            var place2 = place + 1_000_000, peak = 0; for i in 0..<12_000 { let p = rtp(place2 & 0xFFFF, 5, ssrc: mac.base, [0x62, 1, i == 0 ? 0x93 : 0x13] + [UInt8](repeating: 0x91, count: 1400)); p.withUnsafeBytes { r.take($0, place: UInt64(place2), now: 300 + Double(i) / 1e5, into: &out) }; place2 += 1; if i % 50 == 0 { peak = max(peak, r.stored) } }
            XCTAssertLessThan(peak, 60 << 20); if strips > 0 { XCTAssertGreaterThan(peak, 3 << 20) }
        }
        for _ in 0..<100_000 { let b = [UInt8.random(in: 0x80...0x9F, using: &d), 200] + bytes(Int.random(in: 0...80, using: &d)); _ = b.withUnsafeBytes { RTCP.senders($0) } }
    }

    func testThroughput() throws {
        for strips in [1, 4] {
            let offer = try MediaOffer(strips: strips), flow = try MediaFlow.picture(offer), mac = try Sender(down: offer.pictureDown, up: offer.pictureUp, strips: strips, numbers: strips == 4), unit = [UInt8](repeating: 0x91, count: 40_000)
            var wire = (0..<6000).flatMap { mac.send([[$0 == 0 ? 0x28 : 2, 1] + unit], sets: $0 == 0 ? sets : [], strip: $0 % strips, stamp: UInt32($0 / strips * 400)) }
            let size = wire.reduce(0) { $0 + $1.count }; var given = 0; func cpu() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e9 }
            let a = cpu(); for i in wire.indices { given += wire[i].withUnsafeMutableBytes { flow.receive($0, now: Double(i) / 20_000) }.count }; let t = cpu() - a
            print(String(format: "MEDIA throughput, %d strip(s): %.0f packets/s, %.0f MB/s, %.2f µs a packet; 20,000 packets/s take %.1f%% of one core", strips, Double(wire.count) / t, Double(size) / t / 1e6, t / Double(wire.count) * 1e6, t / Double(wire.count) * 2e6)); XCTAssertEqual(given, 6000)
        }
    }
}
