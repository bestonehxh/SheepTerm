import CommonCrypto
import Security
import SheepSSH
import XCTest
@testable import SheepRemoteCore

/// Throwaway RSA keys made for these tests; they open nothing.
let mac2048 = (key: "MIIEogIBAAKCAQEA32wl6MxbXzMKUS6v8bdXuNXdqaBzSocAiM0D8Rmw7SRQJ/OidE0xbqFZmdmUFr2grB+cGsa4t72COpH1Fg4iUYVZQo/0sEEV7u3sQ2O5YolxTuU4OooE1ZkKKWYp2MFpnVfQQc76KKQfv2QQigT/xlMMmTPOpcSw7IdTXKr7aCdziFvVpHxZSBE9bBRWZNANYTPwbYJfvOLyHaKCUPeQSaTL2p/AChUziubQ23+XGgwUp3Rg6QBfrDJRfWmRVUAUXe/+G9JRYYD9FPgflXteftmiIEmUGnjz2uVJPJhPyfA1jnTSBK9ItKgVgtVextXW7MJXLdS4bAsR9eEY2r3OpwIDAQABAoIBACr5pHkZBeJT8QIYluNJvufgy1hbcpG9Ug7+UGnJ5UxYFcr5hCAW0RFUm+WKAoA1TXiOQ/qqitFc9HXLqXbqlRNVMQwqoIhenJdu0GlN/1TC1zazxJMOBUwIufmomxgEbApF39sostmqaCjqWHwT5hcB1oSJgJBGOznj9db3VJB92intSQTbDx87AdmrxeyTqQGyc1MlwCkb+m8sFxJ+ZXCiLg94BNHnFRddhbVAPrhGsIdL6x6CRjiTTZONspkq2pzodp5AskE+swcTEhDQifKedIUuvf8lIOZ1kzTwQfStFKTXSXSwKa+9gZYJNwOTcKGVO0+7jqoIOMlQGE2VtNECgYEA8lbm/QEIRdETYiEKgTTbjzyJQaQVDWvmh2hMU96QJl96QJ/YpL/6mVmI0xwk5su4L/V8Ai4XyNmWVbusYTU+xxYmb6LFlxLvvKuix8BDAY30agy1XEtBpw75Umnv8axtoJqlZdU11ZFKqjSmHRxF7N6Q5dvp3nj1Q0bsrC1Cds0CgYEA7ARDMd44+xbu41yh8kLPIocMdt4JtKETvUwM5+0nsHFsfU47I7LQF9ktowmE7fMoYLHhQFdKdTdi3/VV5kSxK/sAhN9/AntjOobb4R2qhJlR7H+M17cbrjN7WAvQjxQlv5mviIke6PdF1c8Ko/sDLVWt6UdhXAyyFFk87l6lk0MCgYBfedVvgGSd/Q1B7/qPhR+rgxIghmC09PnSB0lrEZiBRcSIiXF1Fx3IJPo/EiuHsmNSocjFoxtDylXsWRBFDBE7poJmIR7vsko5bvWm9RxxFFhjH7akMhIfm0qnKY2bDW/zgnn/cMzQ43kjLbL0bRsvg1Ba/xVYzRbz9pFwFDTHUQKBgFKc+1hNTOy3Dk+PcTB3qkGPvBEvj34mk95C7JGSNb5RNYR3CcRpJuXyI0NaZalU3+FY4lu/MlTtWjLCkZrUmJ+ocHoSMUcRIZ6u7fBSjgl0EXUTAJ3RfmLvqlEbcZljmAMFLKhCNwuc4lkA69ySVH5d604oqi+qUftFcUqO3q45AoGAa+kY/OizvkXcN7BkRunaZ6fvrpnzD11rJ/zqN+sEefSGJOWYsUINbmkQ14yWEcwrR6uVmYFRqA3JkGs+BzAdH1sF30brwpMgHnh7PkNiRKjb8VO48Kuw9sRaeb8fn1x6Td4MW1DBmDmWEvOSPHYFEqMqRRpenBEMfB/Z86NICU4=", spki: "MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEA32wl6MxbXzMKUS6v8bdXuNXdqaBzSocAiM0D8Rmw7SRQJ/OidE0xbqFZmdmUFr2grB+cGsa4t72COpH1Fg4iUYVZQo/0sEEV7u3sQ2O5YolxTuU4OooE1ZkKKWYp2MFpnVfQQc76KKQfv2QQigT/xlMMmTPOpcSw7IdTXKr7aCdziFvVpHxZSBE9bBRWZNANYTPwbYJfvOLyHaKCUPeQSaTL2p/AChUziubQ23+XGgwUp3Rg6QBfrDJRfWmRVUAUXe/+G9JRYYD9FPgflXteftmiIEmUGnjz2uVJPJhPyfA1jnTSBK9ItKgVgtVextXW7MJXLdS4bAsR9eEY2r3OpwIDAQAB")
let mac4096 = (key: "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", spki: "MIICIjANBgkqhkiG9w0BAQEFAAOCAg8AMIICCgKCAgEAxVcuLVHtKW3weUALbxgZ/EApYO0J1UTJN9V/MdCQJQqnUYkqUhBP9pRxztkZbvg6Vr4CAXGwBdqj4R8UN0djdDGoxPGdH8IasBPrtk0fdYWhDXMN+Hh06zBTNRZLFTxpLpDfDS4zyEKD3DilOjMIa9coFLy8WovuhTe3GxyxZNhgPu4vr1zFHEqc185HWUj0raI4ayFpaosR63cjnUi0sES5oBTf9X5tQEmgGRwI7bgjGEKuJd8a1JXgpcX8J3ah/5jvg6zlXSQIaUrWwCyvIwOBglKsYmyL95FHbjhC3iUyUyZvG8bMsb8WyFEhJsrL50nPTeDLjkeE1tOVKDAL4we4Twz7BsbpXE2qUVoc7jEsdHC1sJgToz7Zme4Kzt8txCbyu3jfc7ui5xkLuI1hN/htxuVX1DLhyJ9j+7ApNmEYeUOUntuIhbCrCzoJXmhrZAlqeDo71lEypGnex0/b+D1vBfGF/xkwD467n0QSm5sNfZT/EQL/WlA6++v8qZf6Huiq83GeSaczZ+8eXMXbINDF+D8n1CK1eWoX3DJ2NTPA/zyoemU2cEdgvrfhDZmUcBA4eZFxIlLPjlspicIfBukJCAomsDqk6CYDTMeHtO5OgF5e+pq5HZg/tOKgBNnDk7WFIYdpHzFFaIgJYq/9xywJ3mRzCQpnBVO7ADexSlECAwEAAQ==")
private let spki1024 = "MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQDMAXaSkrAsEhB7SZw3QANKnnxT1WGSffq7d5DmIc86wDnUSvmyzEJ3dt1MuUkTiOBrKmGAcYsjf0A0uy+ZSRULbpPJwyDEErpshf82gYvdI1NsFpDX4LhSZQ8irca2K5i8GaEZB8Rtk1dKTlNOBUOJu2ttYOmeWh6H+14w6gCcMQIDAQAB"

/// Login 33 (SRP), login 30 and the encrypted records of a Mac session: published vectors, and a Mac of our own that plays the other half.
final class AppleLoginTests: XCTestCase {
    static func hex(_ s: String) -> [UInt8] { let c = Array(s.filter(\.isHexDigit)); return stride(from: 0, to: c.count, by: 2).map { UInt8(String(c[$0...($0 + 1)]), radix: 16)! } }
    func hex(_ s: String) -> [UInt8] { Self.hex(s) }
    static func sum(_ b: [UInt8]) -> String { sha256(b).map { String(format: "%02x", $0) }.joined() }
    static func be32(_ v: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> (24 - 8 * $0)) } }
    static func long(_ b: [UInt8]) -> [UInt8] { [UInt8(b.count >> 8), UInt8(b.count & 255)] + b }
    static func bytes(_ base64: String) -> [UInt8] { Array(Data(base64Encoded: base64)!) }
    static let options = Array("mda=SHA-512,replay_detection,conf+int=ChaCha20-Poly1305,kdf=SALTED-SHA512-PBKDF2".utf8)
    static let small = SRPMath.Group(n: hex("a918db7c449db19bd81f9c022f283feb"), g: 5)
    static let salt = (0xA0...0xBF).map { UInt8($0) }

    /// The Mac's half, from the note: other formulas (verifier, b) and slow plain arithmetic, so agreement means something.
    final class FakeMac {
        let group: SRPMath.Group, key: SecKey, spki: [UInt8], user: String, password: String, b: BigUInt
        var rounds = 1000, salt = AppleLoginTests.salt, options = AppleLoginTests.options, result = 0
        var n: [UInt8]?, g: [UInt8]?, publicB: [UInt8]?, spoil: ((inout [UInt8]) -> Void)?, behind: [UInt8] = []
        private(set) var name: String?, said: [[UInt8]] = [], sessionKey: [UInt8] = []
        private var buf: [UInt8] = [], v = BigUInt(), pub = BigUInt()
        init(user: String, password: String, group: SRPMath.Group = .apple, rsa: (key: String, spki: String) = mac2048, b: [UInt8] = SheepRemoteCore.random(64)) {
            self.group = group; self.user = user; self.password = password; self.b = BigUInt(bigEndian: b); spki = AppleLoginTests.bytes(rsa.spki)
            key = SecKeyCreateWithData(Data(AppleLoginTests.bytes(rsa.key)) as CFData, [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate] as CFDictionary, nil)!
        }
        func decrypt(_ d: [UInt8]) -> [UInt8]? { SecKeyCreateDecryptedData(key, .rsaEncryptionPKCS1, Data(d) as CFData, nil).map { Array($0 as Data) } }
        static func payload(_ p: [UInt8]) -> [UInt8] { be32(p.count + 10) + be32(2) + [UInt8((p.count + 4) >> 8), UInt8((p.count + 4) & 255)] + be32(p.count) + p }
        static let refusal: [UInt8] = [0, 0, 0, 6, 0, 0, 0, 2, 0, 0]
        /// What the Mac answers to one message of the client, or nil while it is not whole.
        func hear(_ d: [UInt8]) throws -> [UInt8]? {
            buf += d; if said.isEmpty, let f = buf.first { XCTAssertEqual(f, 33); if buf.count > 0 { buf.removeFirst() } }
            guard buf.count >= 4 else { return nil }
            var r = In(buf); let n = try r.be16() << 16 | r.be16(); guard r.left == n else { return nil }
            XCTAssertEqual(try r.take(6), [1, 0] + Array("RSA1".utf8)); let kind = try r.be16(), count = try r.be16(); var c = try r.sub(count)
            XCTAssertTrue(try r.take(r.left).allSatisfy { $0 == 0 }); said.append(buf); buf = []
            func be32(_ c: inout In) throws -> Int { try c.be16() << 16 | c.be16() }
            let N = BigUInt(bigEndian: group.n), size = group.n.count, G = BigUInt(UInt64(group.g)), k = BigUInt(bigEndian: sha512(group.n + group.padded))
            switch said.count {
            case 1: XCTAssertEqual(kind, 0); XCTAssertEqual(count, 0); return AppleLoginTests.be32(spki.count + 7) + [0, 1, 0, 0] + AppleLoginTests.long(spki) + [0]
            case 2:
                XCTAssertEqual(kind, 2); let plain = try XCTUnwrap(decrypt(try c.take(count))); var p = In(plain); XCTAssertEqual(try be32(&p), plain.count - 4)
                name = String(decoding: try p.take(try be32(&p)), as: UTF8.self); XCTAssertEqual(try p.take(p.left), [0, 0, 0])
                let P = pbkdf2Own(Array(password.utf8), salt, rounds: rounds, count: 128), x = BigUInt(bigEndian: sha512(salt + sha512([0x3A] + P)))
                v = G.power(x, modulus: N); pub = (k * v + G.power(b, modulus: N)) % N
                return FakeMac.payload([0] + AppleLoginTests.long(self.n ?? group.n) + AppleLoginTests.long(g ?? [group.g]) + [UInt8(salt.count)] + salt + AppleLoginTests.long(publicB ?? group.pad(pub)) + AppleLoginTests.be32(rounds >> 32) + AppleLoginTests.be32(rounds) + AppleLoginTests.long(options))
            case 3:
                XCTAssertEqual(kind, 2); XCTAssertEqual(try be32(&c), count - 4); let a = try c.take(try c.be16()), m1 = try c.take(try c.u8()); XCTAssertEqual(a.count, size)
                XCTAssertEqual(try c.take(try c.be16()), options); XCTAssertEqual(try c.u8(), 16); try c.skip(16); XCTAssertEqual(c.left, 0)
                let u = BigUInt(bigEndian: sha512(a + group.pad(pub))), A = BigUInt(bigEndian: a), S = ((A * v.power(u, modulus: N)) % N).power(b, modulus: N), K = sha512(group.pad(S))
                let want = sha512(zip(sha512(group.n), sha512(group.padded)).map { $0 ^ $1 } + sha512([]) + salt + a + group.pad(pub) + K)
                guard m1 == want, name == user else { return FakeMac.refusal + [0, 0, 0, 1] }
                sessionKey = K; var m2 = sha512(a + m1 + K); spoil?(&m2)
                return FakeMac.payload([UInt8(m2.count)] + m2 + [16] + [UInt8](repeating: 0xD0, count: 16) + [0, 0, 0, 0, 0, 0]) + AppleLoginTests.be32(result) + behind
            default: XCTFail("a message too many"); return nil
            }
        }
    }
    /// The whole conversation, the Mac's bytes in pieces of `cut`.
    @discardableResult func talk(_ m: FakeMac, user: String? = nil, password: String? = nil, cut: Int = .max, random: @escaping (Int) -> [UInt8] = SheepRemoteCore.random) throws -> AppleSRP {
        let c = AppleSRP(group: m.group, random: random); var turns = 0
        while c.loginKey == nil {
            turns += 1; guard turns < 6 else { XCTFail("no end"); break }
            let out = c.takeOutput(); XCTAssertFalse(out.isEmpty)
            guard let back = try m.hear(out) else { XCTFail("not a whole message"); break }
            var at = 0
            while at < back.count { let n = min(cut, back.count - at); try c.feed(Array(back[at..<at + n])); at += n; if at < back.count, c.loginKey == nil { XCTAssertTrue(c.takeOutput().isEmpty, "answered half a message") } }
            if c.waitsForOwner { XCTAssertEqual(c.serverKey, m.spki); XCTAssertTrue(c.takeOutput().isEmpty, "nothing leaves before the key is accepted"); try c.proceed(user: user ?? m.user, password: password ?? m.password) }
        }
        return c
    }
    func refused(_ want: Bool, _ says: String = "", file: StaticString = #filePath, line: UInt = #line, _ work: () throws -> Any) {
        do { _ = try work(); XCTFail("went through", file: file, line: line) } catch {
            let e = error as? RemoteError; XCTAssertEqual(e?.refused, want, "\(error)", file: file, line: line); if !says.isEmpty { XCTAssertTrue("\(error)".contains(says), "\(error)", file: file, line: line) }
        }
    }

    // MARK: Published vectors
    func testSmallGroupVectors() throws {
        let P = try SRPMath.stretch("xyz", salt: Self.salt, rounds: 1000)
        XCTAssertEqual(P, hex("4a15633f03056c7a493f27735b6c1832fc49db1695a8d85b08511888d3f4d0c484fdb044e552828e4e007dacb89cfb7cee9810b65356f76c1af050b05dfa60318e1440f2b2858a00644f969b6fe9a1bfb7737732b293a9d448ca0352e3a0c6e9fdd338bd4c9415571bf6690a9affbe952394dd69a1c896495faa4b010872f7c1"))
        XCTAssertEqual(pbkdf2Own(Array("xyz".utf8), Self.salt, rounds: 1000, count: 128), P)
        let r = try SRPMath(Self.small, stretched: P, salt: Self.salt, b: hex("29c9995ab1be3d370b18d7206397303b"), secret: hex("102132435465768798a9bacbdcedfe0f"))
        XCTAssertEqual(r.x, hex("22cf1dfa490e70bae6c50f72509bb3dc853f6faab597bfdb8bd56ce68d66750d708ffe41350f5a286354e9ce5f68135db4b207b920d9cdbd61a67a69d368771e"))
        XCTAssertEqual(r.k, hex("43e53e3a574e9be1e248c6f8ca5078028e9d3af34ee5057edfeded320f3f9b1d1397cb21d48119ae247ea448be4f8fb45bbe7a1bf903f1e5ccc1dde38fe2492d"))
        XCTAssertEqual(r.a, hex("0818fd9ef88fd0237a3fcb30de2c4061"))
        XCTAssertEqual(r.u, hex("f9ce86aa636c429658c5172e92a6f74f2cbcea63fa2186482d79e29eba01dfe00caa76baca0601a53fc5719d1e67f2b1ca470f156484dc8d36b32963cdc5305a"))
        XCTAssertEqual(r.s, hex("661d5f629c19b89103671d6aa09cdaf6"))
        XCTAssertEqual(r.sessionKey, hex("e3b3cbea1fb9a5a93af5af8c16030aa0cac9fee08e942e8e7d4cbf180844f7f84349ac7f5bf6448ebdda3883e2859ab906692915a8372a7ff3e97ae2a43aa91e"))
        XCTAssertEqual(r.proof, Self.proof); XCTAssertNotEqual(r.proof.prefix(4), [0x03, 0x43, 0x6D, 0xC4], "the form a Mac refuses: g undigested at full length")
        XCTAssertEqual(r.answer, Self.answer); XCTAssertEqual(r.loginKey, hex("e998dcbbc9ecf3403c77431faf1790e9"))
    }
    static let proof = hex("90c29886c6c21f5595b3f1c5549fb297ac05876e9b9c1ae9dea5b7ab01b171f3023327f956f41072320b11636f353d67a34574e0e39d960b5ee95222e29dd937")
    static let answer = hex("1128b566314268b1f468dc4f03f034fe19421791fe2c38e1974d8f10877e36bdf90a77a67b580f97e7e9ea84c31e2662ee64cdb8f377fac19fb43023bfdcfe42")
    func testRealGroupVectors() throws {
        XCTAssertEqual(Self.sum(SRPMath.Group.apple.n), "4ee95187682bcb230ad26a95205f6920e84708f6251b3894329b09ec23919e33")
        let P = try SRPMath.stretch("xyz", salt: Self.salt, rounds: 1000), a = (0x40...0x7F).map { UInt8($0) }, b = (0x80...0xBF).map { UInt8($0) }
        // B is given only by its digest, so it is made from the formula for the Mac's side first.
        let N = BigUInt(bigEndian: SRPMath.Group.apple.n), x = BigUInt(bigEndian: sha512(Self.salt + sha512([0x3A] + P))), v = BigUInt(5).power(x, modulus: N), k = BigUInt(bigEndian: sha512(SRPMath.Group.apple.n + SRPMath.Group.apple.padded))
        XCTAssertEqual(Self.sum(v.bigEndianBytes(count: 512)), "788bff993f0b6cb3654afe4f4292087c430dd3300eac13a6af73de5078414464")
        let B = ((k * v + BigUInt(5).power(BigUInt(bigEndian: b), modulus: N)) % N).bigEndianBytes(count: 512); XCTAssertEqual(Self.sum(B), "e4bb59321639272bf185f80ccea85838ac35684ab195f102b60475bebe0602ea")
        let r = try SRPMath(.apple, stretched: P, salt: Self.salt, b: B, secret: a)
        XCTAssertEqual(r.k, hex("c158ee9a25ae466efb21bba628c11779830a250e70ba0f9143e0836b992dca971b0742850f5e5c66c05d071733c69f2fd2244419ae3dd4563eae4f7857ffaad6"))
        XCTAssertEqual(Self.sum(r.a), "371133b288b5c529b790825f58de9db711ee411a7a55aa905ef9d320456da2c5"); XCTAssertEqual(Self.sum(r.s), "6a90bca4805a935ba4248e95012aa81991fc92032f5980f1d9fea7b1e68b1c85")
        XCTAssertEqual(r.u, hex("a96fcc4e2f236f3fc3c6d2708dd7eae6900b53f84b8282d677329692d3b948ca8dedf940ed6c078631fdece914785ee0d175b1770f8084e09162293854ef740c"))
        XCTAssertEqual(r.sessionKey, hex("12c3fa1381e2caf04c3b33525f54418f0497e9e034186f19567efcbc8bfaaf3dea23ec78af509c84368ab3d34fc989c185a501c34961420d447a68922dddd937"))
        XCTAssertEqual(r.proof, hex("b039fbc2fdce1cbab1ac6fdb43eed2198bfadcdbeaddff45310b08b91f02164beef2521383166d64bed13f4881c365466cfe7b250b5c69d968d01f8332c0e7e4"))
        XCTAssertEqual(r.answer, hex("ffd5d0ff3bf93a204debd985b0690a5c3451fae1006fb692f197b532e59d8fb89b82aa8b4e8883a3e1fdbb854470197e3f3a77f06ccf69a8b6126f82e1736173"))
        XCTAssertEqual(r.loginKey, hex("d7d15c6a36042fbcdd1bce904aa77194"))
    }
    /// The messages of the small login, byte for byte.
    func testVectorMessages() throws {
        let m = FakeMac(user: "ann", password: "xyz", group: Self.small, b: hex("0f1e2d3c4b5a69788796a5b4c3d2e1f0"))
        let c = AppleSRP(group: Self.small) { n in n == 64 ? [UInt8](repeating: 0, count: 48) + self.hex("102132435465768798a9bacbdcedfe0f") : n == 16 ? (0xC0...0xCF).map { UInt8($0) } : [UInt8](repeating: 9, count: n) }
        let ask = c.takeOutput(); XCTAssertEqual(ask, [0x21] + hex("0000000a01005253413100000000")); let key = try m.hear(ask)!
        XCTAssertEqual(key.prefix(10), hex("0000012d000100000126")[...]); try c.feed(key); try c.proceed(user: "ann", password: "xyz")
        let hello = c.takeOutput(); XCTAssertEqual(hello.count, 654); XCTAssertEqual(hello.prefix(14), hex("0000028a01005253413100020100")[...])
        XCTAssertEqual(m.decrypt(Array(hello[14..<270])), hex("0000000a00000003616e6e000000")); XCTAssertEqual(hello[270...], [UInt8](repeating: 0, count: 384)[...])
        let challenge = try m.hear(hello)!
        XCTAssertEqual(challenge, hex("000000ad0000000200a7000000a3000010a918db7c449db19bd81f9c022f283feb00010520") + Self.salt + hex("001029c9995ab1be3d370b18d7206397303b00000000000003e80050") + Self.options)
        try c.feed(challenge)
        let proof = c.takeOutput(); XCTAssertEqual(proof, hex("0000024401005253413100 0200ba000000b600100818fd9ef88fd0237a3fcb30de2c406140") + Self.proof + [0, 0x50] + Self.options + hex("10c0c1c2c3c4c5c6c7c8c9cacbcccdcecf") + [UInt8](repeating: 0, count: 384))
        XCTAssertNil(c.loginKey); try c.feed(hex("0000006200000002005c0000005840") + Self.answer + hex("10d0d1d2d3d4d5d6d7d8d9dadbdcdddedf000000000000")); XCTAssertNil(c.loginKey, "not before the Mac says so")
        try c.feed([0, 0, 0, 0]); XCTAssertEqual(c.loginKey, hex("e998dcbbc9ecf3403c77431faf1790e9"))
    }

    // MARK: The login against a Mac of our own
    func testFullLogin() throws {
        for (user, password, rsa) in [("nok", "p@ss", mac2048), ("สมชาย", "รหัสผ่าน ß", mac4096), ("a", "", mac2048)] {
            let m = FakeMac(user: user, password: password, rsa: rsa); m.rounds = 19_417; m.behind = [1, 2, 3]; let c = try talk(m)
            XCTAssertEqual(m.name, user); XCTAssertEqual(c.loginKey, Array(sha256(m.sessionKey).prefix(16))); XCTAssertEqual(c.rest, [1, 2, 3]); XCTAssertTrue(c.takeOutput().isEmpty)
            if rsa.key == mac2048.key { XCTAssertEqual(m.said[1].count, 654) }; XCTAssertEqual(m.said[2].count, 1080)
            for s in m.said where !password.isEmpty { XCTAssertNil(Data(s).range(of: Data(password.utf8))); XCTAssertNil(Data(s).range(of: Data(user.utf8 + [0, 0, 0]))) }
        }
    }
    func testEveryMessageInSingleBytes() throws { for cut in [1, 2, 3, 7, 100] { let m = FakeMac(user: "u", password: "p", group: Self.small); XCTAssertNotNil(try talk(m, cut: cut).loginKey) } ; XCTAssertNotNil(try talk(FakeMac(user: "u", password: "p"), cut: 1).loginKey) }
    func testRefusals() throws {
        refused(true, "wrong") { try talk(FakeMac(user: "u", password: "right"), password: "wrong") }
        refused(true, "wrong") { try talk(FakeMac(user: "u", password: "p", group: Self.small), user: "v") }
        refused(true, "may not") { let m = FakeMac(user: "u", password: "p", group: Self.small); m.result = 1; return try talk(m) }
        // A refusal in place of the challenge, and in place of the key.
        let c = AppleSRP(group: Self.small); try c.feed(try FakeMac(user: "u", password: "p").hear(c.takeOutput())!); try c.proceed(user: "u", password: "p"); refused(true) { try c.feed(FakeMac.refusal) }
        refused(true) { try c.feed([]) }; XCTAssertNil(c.loginKey)
        refused(false) { try AppleSRP().feed(FakeMac.refusal) }
    }
    func testAnImpostorIsCaught() throws {
        for i in [0, 31, 63] { refused(false, "prove") { let m = FakeMac(user: "u", password: "p", group: Self.small); m.spoil = { $0[i] ^= 1 }; return try talk(m) } }
        refused(false, "prove") { let m = FakeMac(user: "u", password: "p", group: Self.small); m.spoil = { $0.removeLast() }; return try talk(m) }
        refused(false, "prove") { let m = FakeMac(user: "u", password: "p", group: Self.small); m.spoil = { $0 = [] }; return try talk(m) }
    }
    func testUnsafeChallenges() throws {
        func with(_ group: SRPMath.Group, _ change: @escaping (FakeMac) -> Void, _ says: String = "", line: UInt = #line) {
            let m = FakeMac(user: "u", password: "p", group: group); change(m); refused(false, says, line: line) { try talk(m) }
            XCTAssertEqual(m.said.count, 2, "no proof was sent", line: line)
        }
        for g in [Self.small, .apple] {
            let n = BigUInt(bigEndian: g.n), size = g.n.count, one = BigUInt(1)
            for b in [BigUInt(), one, n - one, n] { with(g, { $0.publicB = b.bigEndianBytes(count: size) }, "unsafe") }
            with(g, { $0.publicB = [UInt8](repeating: 0xFF, count: size) }, "unsafe"); with(g, { $0.publicB = [] }); with(g, { $0.publicB = [0] + g.pad(BigUInt(9)) })
            with(g, { $0.g = [2] }, "trust"); with(g, { $0.g = [0, 5] }, "trust"); with(g, { $0.g = [] }, "trust")
            with(g, { var x = g.n; x[size / 2] ^= 1; $0.n = x }, "trust"); with(g, { $0.n = [] }, "trust")
        }
        with(.apple, { $0.n = Self.small.n }, "trust"); with(.apple, { $0.n = DHGroup.group14.prime.bigEndianBytes() }, "trust")
        for r in [0, 1, 999, 5_000_001, 1 << 31, 0xFFFF_FFFF, 1 << 32 + 1000] {     // the last: small only if the upper half is dropped
            let m = AppleSRP(group: Self.small), f = FakeMac(user: "u", password: "p", group: Self.small); try m.feed(try f.hear(m.takeOutput())!); try m.proceed(user: "u", password: "p")
            var reply = try f.hear(m.takeOutput())!; let at = reply.count - 2 - Self.options.count - 8; reply.replaceSubrange(at..<at + 8, with: Self.be32(r >> 32) + Self.be32(r))
            refused(false, "password setting") { try m.feed(reply) }; XCTAssertTrue(m.takeOutput().isEmpty)
        }
        with(Self.small, { $0.salt = [] }); with(Self.small, { $0.salt = [UInt8](repeating: 1, count: 65) }); with(Self.small, { $0.options = [UInt8](repeating: 65, count: 1025) }); with(Self.small, { $0.options = [UInt8](repeating: 65, count: 5000) })
        with(Self.small, { $0.options = Array("mda=SHA-1,kdf=SALTED-SHA512-PBKDF2".utf8) }, "method"); with(Self.small, { $0.options = Array("mda=SHA-512,kdf=NEW".utf8) }, "method")
        let ok = FakeMac(user: "u", password: "p", group: Self.small); ok.options = []; XCTAssertNotNil(try talk(ok).loginKey)
    }
    func testKeyMessageAndName() throws {
        func key(_ k: [UInt8], head: [UInt8] = [0, 1, 0, 0]) -> [UInt8] { Self.be32(k.count + 7) + head + Self.long(k) + [0] }
        let good = Self.bytes(mac2048.spki); let c = AppleSRP(); _ = c.takeOutput(); try c.feed(key(good)); XCTAssertTrue(c.waitsForOwner)
        refused(false) { try c.feed([1]) }; try c.proceed(user: "u", password: "p"); XCTAssertTrue(c.takeOutput().isEmpty, "an error is final")
        refused(false) { try AppleSRP().feed(key(Self.bytes(spki1024))) }; refused(false) { try AppleSRP().feed(key(good, head: [0, 2, 0, 0])) }
        for n in [0, 5, 1025, 0x7FFF_FFFF, 0xFFFF_FFFF] { refused(false) { try AppleSRP().feed(Self.be32(n)) } }
        for i in 0..<good.count { XCTAssertThrowsError(try AppleSRP().feed(key(Array(good[..<i])))) }
        // Exponent 65536 (even), 1, a modulus with its last bit cleared.
        let e = good.count - 1; for (at, v) in [(e, 0), (e - 2, 0)] as [(Int, UInt8)] { var b = good; b[at] = v; refused(false) { try AppleSRP().feed(key(b)) } }
        var even = good; even[e - 5] &= 0xFE; refused(false) { try AppleSRP().feed(key(even)) }
        for (n, fits) in [(234, true), (235, false)] {
            let c = AppleSRP(); try c.feed(key(good))
            if fits { try c.proceed(user: String(repeating: "n", count: n), password: "p"); XCTAssertEqual(c.takeOutput().count, 15 + 654) } else { refused(false, "too long") { try c.proceed(user: String(repeating: "n", count: n), password: "p") } }
        }
    }
    func testRSAPaddingHoldsNoZero() throws {
        let m = FakeMac(user: "u", password: "p"), k = try RSAPublic(spki: m.spki); var calls = 0
        for n in [0, 1, 245] { let t = [UInt8](repeating: 0, count: n), c = try k.encrypt(t) { calls += 1; return (0..<$0).map { UInt8(truncatingIfNeeded: $0 &* 3 + calls) } }; XCTAssertEqual(c.count, 256); XCTAssertEqual(m.decrypt(c) ?? [1], t) }
        XCTAssertNotEqual(try k.encrypt([1], random: SheepRemoteCore.random), try k.encrypt([1], random: SheepRemoteCore.random))
    }
    func testModularArithmetic() {
        for bits in [64, 128, 200, 1024] { for _ in 0..<300 {
            var n = SheepRemoteCore.random(bits / 8); n[0] |= 0x80; n[n.count - 1] |= 1; let N = BigUInt(bigEndian: n), f = MontgomeryContext(modulus: N)!
            let a = BigUInt(bigEndian: SheepRemoteCore.random(bits / 8 + 3)), b = [BigUInt(), BigUInt(1), N - BigUInt(1), BigUInt(bigEndian: SheepRemoteCore.random(bits / 8))].randomElement()!
            XCTAssertEqual(f.multiply(a, b), (a * b) % N); XCTAssertEqual(f.subtract(a, b), (a % N + N - b % N) % N); XCTAssertTrue(f.subtract(a, a).isZero)
        } }
    }
    func testPBKDF2BothWays() throws { for (p, r) in [([], 1), ([0], 2), ([UInt8](repeating: 7, count: 200), 3)] as [([UInt8], Int)] { for n in [1, 64, 65, 128] { XCTAssertEqual(try pbkdf2(p, [1, 2, 3], rounds: r, count: n), pbkdf2Own(p, [1, 2, 3], rounds: r, count: n)) } } }

    // MARK: Records
    static let loginKey = hex("e998dcbbc9ecf3403c77431faf1790e9"), change = hex("00000001daf0bd7db2cc8e1d09090720d9ee72a2087169cc3a3190f2f9eafc50b07a456c")
    static let keys = AppleRecords.Keys(key: hex("5ac31e7790d24b86a1fc3d0862e5974b"), iv: hex("e7024d9b36f8c1550a6eb372dd1948af"))
    static let bell = hex("00207b20c2cc1b85de77e40e8db98cb25aadfd3c0584dcded761a2d67d110e4f1835")
    func open(_ o: AppleRecords.Opener, _ d: [UInt8]) throws -> [UInt8] { var got: [UInt8] = []; try o.open(d) { got += $0 }; return got }
    /// Digest right, count at our choice: what only the holder of the key can send.
    func record(count: Int, inside: Int, counter: UInt32 = 0) throws -> [UInt8] {
        let d = [UInt8(count >> 8), UInt8(count & 255)] + [UInt8](repeating: 5, count: inside - 22), all = d + sha1(Self.be32(Int(counter)) + d)
        return [UInt8(all.count >> 8), UInt8(all.count & 255)] + (try BlockCipherStream(mode: .cbcEncrypt, key: Self.keys.key, iv: Self.keys.iv).process(all))
    }
    func testRecordVectors() throws {
        XCTAssertEqual(try AppleRecords.keys(change: Self.change, loginKey: Self.loginKey), Self.keys)
        let s = try AppleRecords.Sealer(Self.keys) { (0..<$0).map { 0xF1 + UInt8($0) } }
        XCTAssertEqual(try s.seal(hex("0300000000000500 02d0")), hex("002077ec00f70a2a621a66eedc557737bc4fa4926879fdf8c13ff89099069bacad8a"))
        XCTAssertEqual(try s.seal(hex("0a000001")), hex("002003f4e8d608c4a021e523651be0efbeada31b3bb775f2c851d6ab2dab742287b7"))
        XCTAssertEqual(try s.seal(hex("0401000000000061")), hex("00208db06b14bee1791717f26c9e9e72a6408bb48e6e0707b15c46004e728b229a5b"))
        XCTAssertEqual(try s.seal([]), []); let o = try AppleRecords.Opener(Self.keys); XCTAssertEqual(try open(o, Self.bell), [2]); XCTAssertEqual(o.opened, 1)
    }
    func testRecordsThatMustBeRefused() throws {
        for bit in 0..<256 { var b = Self.bell; b[2 + bit / 8] ^= 1 << (bit % 8); let o = try AppleRecords.Opener(Self.keys); refused(false) { try open(o, b) }; refused(false) { try open(o, Self.bell) } }
        let twice = try AppleRecords.Opener(Self.keys); XCTAssertEqual(try open(twice, Self.bell), [2]); refused(false) { try open(twice, Self.bell) }
        for size in ["0000", "0010", "001f", "fff1", "ffff"] { refused(false, "size") { try open(try AppleRecords.Opener(Self.keys), hex(size)) } }
        XCTAssertEqual(try open(try AppleRecords.Opener(Self.keys), try record(count: 10, inside: 32)).count, 10)
        for n in [11, 12, 0xFFFF] { refused(false) { try open(try AppleRecords.Opener(Self.keys), try record(count: n, inside: 32)) } }
        refused(false) { try open(try AppleRecords.Opener(Self.keys), try record(count: 3, inside: 32, counter: 1)) }
        for bad in [Array(Self.change.dropLast()), [0, 0, 0, 2] + Self.change[4...], []] { XCTAssertThrowsError(try AppleRecords.keys(change: bad, loginKey: Self.loginKey)) }
        XCTAssertThrowsError(try AppleRecords.keys(change: Self.change, loginKey: [1]))
        struct Stop: Error {}; let o = try AppleRecords.Opener(Self.keys); XCTAssertThrowsError(try o.open(Self.bell) { _ in throw Stop() }); XCTAssertThrowsError(try open(o, []))
    }
    func testRecordRoundTripAtEveryCut() throws {
        let sizes = [1, 9, 10, 11, 26, 27, 1000, 32_746, 65_498, 65_499, 200_000], s = try AppleRecords.Sealer(Self.keys); var plain: [UInt8] = [], wire: [UInt8] = []
        for n in sizes { let m = SheepRemoteCore.random(n); plain += m; wire += try s.seal(m) }
        for cut in [1, 2, 3, 17, 4096, 65_522, .max] {
            let o = try AppleRecords.Opener(Self.keys); var got: [UInt8] = [], at = 0
            while at < wire.count { let n = min(cut, wire.count - at); got += try open(o, Array(wire[at..<at + n])); at += n }
            XCTAssertTrue(got == plain, "cut \(cut)"); XCTAssertEqual(o.opened, sizes.count + 1 + 3)
        }
        let few = try AppleRecords.Sealer(Self.keys), w = try few.seal([1, 2, 3]) + few.seal([UInt8](repeating: 4, count: 40))
        for i in 0...w.count { let o = try AppleRecords.Opener(Self.keys); XCTAssertEqual(try open(o, Array(w[..<i])) + open(o, Array(w[i...])), [1, 2, 3] + [UInt8](repeating: 4, count: 40)) }
    }
    /// The new key arrives in a record, and records under it may sit in the same read.
    func testKeyChangeInTheMiddleOfARead() throws {
        let next = AppleRecords.Keys(key: SheepRemoteCore.random(16), iv: SheepRemoteCore.random(16)), s = try AppleRecords.Sealer(Self.keys)
        var wire = try s.seal([1]) + s.seal([2]); try s.change(to: next); wire += try s.seal([3]) + s.seal([4])
        let o = try AppleRecords.Opener(Self.keys); var got: [UInt8] = []
        try o.open(wire) { got += $0; if $0 == [2] { try o.change(to: next) } }; XCTAssertEqual(got, [1, 2, 3, 4])
        refused(false) { try open(try AppleRecords.Opener(Self.keys), wire) }
    }
    func testRecordSpeed() throws {
        let m = SheepRemoteCore.random(32_746), s = try AppleRecords.Sealer(Self.keys), o = try AppleRecords.Opener(Self.keys); let turns = 3000, mb = Double(m.count * turns) / 1e6; var wire: [[UInt8]] = [], n = 0
        let t0 = DispatchTime.now().uptimeNanoseconds; for _ in 0..<turns { wire.append(try s.seal(m)) }
        let t1 = DispatchTime.now().uptimeNanoseconds; for w in wire { try o.open(w) { n += $0.count } }
        let t2 = DispatchTime.now().uptimeNanoseconds; XCTAssertEqual(n, m.count * turns)
        print(String(format: "records: seal %.0f MB/s, open %.0f MB/s", mb / Double(t1 - t0) * 1e9, mb / Double(t2 - t1) * 1e9))
        let t3 = DispatchTime.now().uptimeNanoseconds, P = try SRPMath.stretch("password", salt: Self.salt, rounds: 130_000), t4 = DispatchTime.now().uptimeNanoseconds
        _ = try SRPMath(.apple, stretched: P, salt: Self.salt, b: SRPMath.Group.apple.pad(BigUInt(9)), secret: [UInt8](repeating: 3, count: 64))
        print(String(format: "login: 130,000 rounds %.0f ms, numbers %.0f ms", Double(t4 - t3) / 1e6, Double(DispatchTime.now().uptimeNanoseconds - t4) / 1e6))
        XCTAssertLessThan(Double(t2 - t0) / 1e9, mb * 2 / 20, "20 MB/s at least")
    }

    // MARK: Noise
    func testRandomBytes() throws {
        var g = SystemRandomNumberGenerator(); func noise(_ n: Int) -> [UInt8] { var b: [UInt8] = []; while b.count < n { withUnsafeBytes(of: g.next() as UInt64) { b += $0 } }; return Array(b.prefix(n)) }
        let mac = FakeMac(user: "u", password: "p", group: Self.small), first = try mac.hear([33] + hex("0000000a01005253413100000000"))!
        let probe = AppleSRP(group: Self.small); _ = probe.takeOutput(); try probe.feed(first); try probe.proceed(user: "u", password: "p"); let second = try mac.hear([UInt8](probe.takeOutput()))!
        var ends = 0
        for i in 0..<100_000 {
            // Plain noise, noise behind a believable head, and the real message with a few bytes changed.
            func spoil(_ m: [UInt8]) -> [UInt8] { var m = m; for _ in 0..<Int.random(in: 1...4) { m[Int.random(in: 0..<m.count)] = UInt8.random(in: 0...255) }; return m }
            let n = Int.random(in: 0...80), c = AppleSRP(group: Self.small)
            let d = i % 3 == 0 ? noise(n) : i % 3 == 1 ? Self.be32(n) + [0, 1, 0, 0] + noise(n) : i % 60 == 2 ? spoil(first) : noise(4)
            do { try c.feed(d) } catch { ends += 1 }
            if i % 20 == 0 { let c = AppleSRP(group: Self.small); try c.feed(first); try c.proceed(user: "u", password: "p"); _ = c.takeOutput(); do { try c.feed(i % 40 == 0 ? spoil(second) : Self.be32(n) + [0, 0, 0, 2] + noise(n)); if c.takeOutput().count > 0 { try c.feed(noise(n)) } } catch { ends += 1 }; XCTAssertNil(c.loginKey) }
            let o = try AppleRecords.Opener(Self.keys); do { try o.open(i % 2 == 0 ? noise(n) : [0, 32] + noise(n)) { _ in XCTFail("noise passed the digest") } } catch { ends += 1 }
        }
        XCTAssertGreaterThan(ends, 50_000)
    }

    // MARK: Login 30
    /// Python's own arithmetic made these: secret 01…20 on our side, 80…9f on the Mac's.
    func testLogin30Vectors() throws {
        let old = hex("FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7EDEE386BFB5A899FA5AE9F24117C4B1FE649286651ECE65381FFFFFFFFFFFFFFFF")
        let x = (1...32).map { UInt8($0) }, y = (0x80...0x9F).map { UInt8($0) }
        for (p, g, server, key, pub) in [(old, 2, "fe628412d9357eea880369f886ac3c4be8c8af2b7ed75c3fc7c771ff5079c150", "6ba017781db457c7d0947e2cbee46dab", "3e5e53f04e5eeec9a4732ead2dc7f2ffad5d7f6aab19395b4a8130e8ec660251"),
                                         (SRPMath.Group.apple.n, 5, "645e94a3319585448c5d5d03fe231d192d6c375f516aa0ab6daad18a78f1f116", "e3c88ea8feeae661b12bfb2937ebca5f", "9d790e441df56c8822a7b75ecdd18b3d18f8f48bba143d6e7408961613841fdf")] as [([UInt8], UInt64, String, String, String)] {
            let Y = BigUInt(g).power(BigUInt(bigEndian: y), modulus: BigUInt(bigEndian: p)).bigEndianBytes(count: p.count); XCTAssertEqual(Self.sum(Y), server)
            let r = try AppleDH(generator: [0, UInt8(g)], prime: p, server: Y).reply(user: "nok", password: "p@ss", secret: x)
            XCTAssertEqual(r.key, hex(key)); XCTAssertEqual(r.bytes.count, 128 + p.count); XCTAssertEqual(Self.sum(Array(r.bytes[128...])), pub)
            let plain = (0..<8).flatMap { try! BlockCipherStream(mode: .cbcDecrypt, key: r.key, iv: [UInt8](repeating: 0, count: 16)).process(Array(r.bytes[$0 * 16..<$0 * 16 + 16])) }
            XCTAssertEqual(plain.prefix(4), [0x6E, 0x6F, 0x6B, 0]); XCTAssertEqual(plain[64..<69], [0x70, 0x40, 0x73, 0x73, 0])
            XCTAssertEqual(try VNCAuth.apple(user: "nok", password: "p@ss", generator: [0, UInt8(g)], prime: p, server: Y, secret: x)[128...], r.bytes[128...])
        }
    }
    func testLogin30RefusesNonsense() throws {
        let p = SRPMath.Group.apple.n, n = BigUInt(bigEndian: p), one = BigUInt(1), y = [UInt8](repeating: 7, count: 512)
        XCTAssertNoThrow(try AppleDH(generator: [0, 5], prime: p, server: y))
        for bad in [BigUInt(), one, n - one, n, n + one] { XCTAssertThrowsError(try AppleDH(generator: [0, 5], prime: p, server: bad.bigEndianBytes(count: 512))) }
        for g in [[], [0, 0], [0, 1], (n - one).bigEndianBytes()] as [[UInt8]] { XCTAssertThrowsError(try AppleDH(generator: g, prime: p, server: y)) }
        var even = p; even[511] = 0xFE; XCTAssertThrowsError(try AppleDH(generator: [0, 5], prime: even, server: y))
        for q in [[], [UInt8](repeating: 0, count: 512), Array(p.prefix(127)), [UInt8](repeating: 0, count: 385) + p.prefix(127), p + p] as [[UInt8]] { XCTAssertThrowsError(try AppleDH(generator: [2], prime: q, server: [UInt8](repeating: 7, count: q.count))) }
        XCTAssertThrowsError(try AppleDH(generator: [2], prime: p, server: Array(y.prefix(128))))
        // Through the client, as a present Mac sends it.
        let c = RFBClient(user: "u", password: "p"), d = Array("RFB 003.889\n".utf8) + [1, 30, 0, 5, 2, 0] + p + y; try d.withUnsafeBufferPointer { try c.feed($0) }; XCTAssertEqual(c.takeOutput().count, 13 + 128 + 512)
    }
}
