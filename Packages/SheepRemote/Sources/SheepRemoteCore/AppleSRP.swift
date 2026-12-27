import Foundation
import SheepSSH
#if canImport(CommonCrypto)
import CommonCrypto
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

func sha512(_ b: [UInt8]) -> [UInt8] { Array(SHA512.hash(data: b)) }

/// PBKDF2-HMAC-SHA512 (RFC 8018).
func pbkdf2(_ password: [UInt8], _ salt: [UInt8], rounds: Int, count: Int) throws -> [UInt8] {
    #if canImport(CommonCrypto)
    var o = [UInt8](repeating: 0, count: count)
    let ok = password.withUnsafeBytes { p in
        // An empty array may have no address, which CommonCrypto takes for a mistake.
        withUnsafeBytes(of: 0 as UInt8) { none in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), (p.baseAddress ?? none.baseAddress!).assumingMemoryBound(to: CChar.self), password.count, salt, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA512), UInt32(rounds), &o, count)
        }
    }
    guard ok == kCCSuccess else { throw RemoteError("the password could not be prepared (\(ok))") }
    return o
    #else
    return pbkdf2Own(password, salt, rounds: rounds, count: count)
    #endif
}
/// The same by hand, for where CommonCrypto is not; compiled everywhere so the tests can compare the two.
func pbkdf2Own(_ password: [UInt8], _ salt: [UInt8], rounds: Int, count: Int) -> [UInt8] {
    let keyed = HMAC<SHA512>(key: SymmetricKey(data: password)); var o: [UInt8] = [], block = 0
    while o.count < count {
        block += 1; var n = Out(); n.be16(block >> 16); n.be16(block)
        var h = keyed; h.update(data: salt + n.b); var u = Array(h.finalize()), t = u
        for _ in 1..<max(rounds, 1) { h = keyed; h.update(data: u); u = Array(h.finalize()); for i in 0..<64 { t[i] ^= u[i] } }
        o += t
    }
    return Array(o.prefix(count))
}

/// RSA, the public half only, PKCS#1 v1.5 (RFC 8017).
struct RSAPublic {
    let size: Int
    private let field: MontgomeryContext, e: BigUInt
    /// From a DER SubjectPublicKeyInfo. The key comes from the network before any login: 2048 to 4096 bits, nothing else.
    init(spki: [UInt8]) throws {
        func bad() -> RemoteError { RemoteError("the Mac sent a login key we cannot use") }
        func number(_ d: inout In) throws -> BigUInt {
            var v = try d.der(2); let b = try v.take(v.left); guard let f = b.first, f < 128 else { throw bad() }; return BigUInt(bigEndian: b)
        }
        var all = In(spki), top = try all.der(0x30), alg = try top.der(0x30), oid = try alg.der(6)
        guard all.left == 0, try oid.take(oid.left) == [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 1, 1, 1] else { throw bad() }
        var bits = try top.der(3); guard top.left == 0, try bits.u8() == 0 else { throw bad() }
        var key = try bits.der(0x30); guard bits.left == 0 else { throw bad() }
        let n = try number(&key); e = try number(&key)
        guard key.left == 0, (2048...4096).contains(n.bitWidth), e.isOdd, e > BigUInt(2), e.bitWidth <= 32, let f = MontgomeryContext(modulus: n) else { throw bad() }
        field = f; size = (n.bitWidth + 7) / 8
    }
    func encrypt(_ m: [UInt8], random: (Int) -> [UInt8]) throws -> [UInt8] {
        guard m.count <= size - 11 else { throw RemoteError("the user name is too long") }
        // The padding ends at the first zero, so it may hold none.
        var pad: [UInt8] = []; while pad.count < size - 3 - m.count { pad += random(size - 3 - m.count - pad.count).filter { $0 != 0 } }
        return field.pow(BigUInt(bigEndian: [0, 2] + pad + [0] + m), publicExponent: e).bigEndianBytes(count: size)
    }
}

/// The numbers of the Mac's SRP. Close to RFC 5054 but not the same: the user name is nowhere, the generator is digested at
/// full length, and the password is stretched first. Only a Mac that knows the account's verifier can answer the proof.
struct SRPMath {
    struct Group: Sendable {
        let n: [UInt8], g: UInt8, field: MontgomeryContext
        init(n: [UInt8], g: UInt8) { self.n = n; self.g = g; field = MontgomeryContext(modulus: BigUInt(bigEndian: n))! }
        /// RFC 3526 group 16, the only one we accept: a weak group of the server's choice would give the password away.
        static let apple = Group(n: DHGroup.group16.prime.bigEndianBytes(count: 512), g: 5)
        func pad(_ v: BigUInt) -> [UInt8] { v.bigEndianBytes(count: n.count) }
        var padded: [UInt8] { pad(BigUInt(UInt64(g))) }
    }
    let k, x, a, u, s, sessionKey, proof, answer: [UInt8]
    var loginKey: [UInt8] { Array(sha256(sessionKey).prefix(16)) }

    static func stretch(_ password: String, salt: [UInt8], rounds: Int) throws -> [UInt8] { try pbkdf2(Array(password.utf8), salt, rounds: rounds, count: 128) }
    /// `b` is the Mac's public number, `secret` ours.
    init(_ q: Group, stretched: [UInt8], salt: [UInt8], b: [UInt8], secret: [UInt8]) throws {
        let f = q.field, one = BigUInt(1), g = BigUInt(UInt64(q.g)), big = BigUInt(bigEndian: b), last = f.modulus - one
        guard big > one, big < last else { throw RemoteError("the Mac sent an unsafe login number") }
        x = sha512(salt + sha512([0x3A] + stretched)); k = sha512(q.n + q.padded)
        let ab = BigUInt(bigEndian: secret), xb = BigUInt(bigEndian: x), pub = f.pow(g, secretExponent: ab, exponentBits: secret.count * 8)
        a = q.pad(pub); u = sha512(a + q.pad(big)); let ub = BigUInt(bigEndian: u)
        // For a hash zero is out of reach; the rule costs nothing.
        guard pub > one, !(ub % f.modulus).isZero else { throw RemoteError("the login numbers are unusable") }
        let v = f.pow(g, secretExponent: xb, exponentBits: 512), base = f.subtract(big, f.multiply(BigUInt(bigEndian: k), v))
        s = q.pad(f.pow(base, secretExponent: ab + ub * xb, exponentBits: max(secret.count * 8, 1024) + 1)); sessionKey = sha512(s)
        let mixed = zip(sha512(q.n), sha512(q.padded)).map { $0 ^ $1 }
        proof = sha512(mixed + sha512([]) + salt + a + q.pad(big) + sessionKey); answer = sha512(a + proof + sessionKey)
    }
}

/// Apple's login 33 in its SRP form (the plain form, which hands the password to whoever swaps the key, is not here).
/// Bytes in, bytes out: `takeOutput` after `init`, `feed` and `proceed`. The Mac's key arrives first and the login stops there
/// until `proceed`, so the owner can compare it with the remembered one and ask; nobody vouches for that key, and it hides only
/// the user name. Remember a new key only once `loginKey` is there: by then the Mac has proved it knows the password.
/// An error is final. `refused` in it = another name or password may work.
final class AppleSRP {
    private enum State { case key, waiting, challenge, proof, result, done, failed(Error) }
    static let maxRounds = 5_000_000, minRounds = 1_000
    /// The Mac's RSA key, DER, exactly as it came.
    private(set) var serverKey: [UInt8]?
    /// 16 bytes, once the Mac has proved itself and let us in.
    private(set) var loginKey: [UInt8]?
    /// What came behind the login; it belongs to the session.
    private(set) var rest: [UInt8] = []
    var waitsForOwner: Bool { if case .waiting = state { return true }; return false }

    private var state = State.key, buf: [UInt8] = [], out: [UInt8], password = "", numbers: SRPMath?
    private let group: SRPMath.Group, draw: (Int) -> [UInt8]

    /// `loginByte` = the choice of login 33, which has to leave in one write with the first message.
    init(group: SRPMath.Group = .apple, random: @escaping (Int) -> [UInt8] = random) { self.group = group; draw = random; out = [33] + AppleSRP.frame(0, []) }
    func takeOutput() -> [UInt8] { defer { out = [] }; return out }

    /// The key is accepted: send the name. The password is used later, for the proof only, and never leaves.
    func proceed(user: String, password: String) throws {
        guard case .waiting = state, let serverKey else { return }
        try finalErrors {
            let name = Array(user.utf8); var m = Out(); m.be32(name.count + 7); m.be32(name.count); m.raw(name); m.zero(3)
            out += AppleSRP.frame(2, try RSAPublic(spki: serverKey).encrypt(m.b, random: draw), filler: 384)
            self.password = password; state = .challenge
        }
    }
    /// Stretching the password takes the Mac's number of rounds: a tenth of a second as a rule, some seconds at our limit.
    func feed(_ d: [UInt8]) throws {
        if case .failed(let e) = state { throw e }
        if case .done = state { rest += d; return }
        buf += d; try finalErrors { while try step() {} }
    }
    private func finalErrors(_ work: () throws -> Void) throws {
        do { try work() } catch { state = .failed(error); buf = []; password = ""; numbers = nil; loginKey = nil; throw error }
    }

    private func step() throws -> Bool {
        switch state {
        case .key:
            guard var d = try frame(1024) else { return false }
            if d.left == 6 { throw RemoteError("the Mac turned this login down") }
            guard try d.be32() == 0x0001_0000 else { throw AppleSRP.odd }
            let key = try d.take(try d.be16()); _ = try RSAPublic(spki: key)     // refuse it before anybody is asked about it
            serverKey = key; state = .waiting; return true
        case .waiting:
            guard buf.isEmpty else { throw AppleSRP.odd }; return false
        case .challenge:
            guard var d = try frame(4096) else { return false }
            guard try payload(&d) else { throw RemoteError("the Mac refused this user", refused: true) }
            guard try d.u8() == 0 else { throw AppleSRP.odd }
            let n = try d.long(), g = try d.long(), salt = try d.short(), b = try d.long(), high = try d.be32(), rounds = try d.be32(), options = try d.long()
            guard n == group.n, g == [group.g] else { throw RemoteError("the Mac uses login numbers we do not trust") }
            guard high == 0, (AppleSRP.minRounds...AppleSRP.maxRounds).contains(rounds) else { throw RemoteError("the Mac asks for an unsafe password setting") }
            guard (16...64).contains(salt.count), (1...n.count).contains(b.count), options.count <= 1024 else { throw AppleSRP.odd }
            // Other digests would only look like a wrong password.
            let list = String(decoding: options, as: UTF8.self).split(separator: ",")
            for (name, ours) in [("mda=", "SHA-512"), ("kdf=", "SALTED-SHA512-PBKDF2")] {
                let have = list.filter { $0.hasPrefix(name) }; guard have.isEmpty || have.contains(where: { $0.dropFirst(4) == ours }) else { throw RemoteError("the Mac uses a login method we do not know") }
            }
            let s = try SRPMath(group, stretched: try SRPMath.stretch(password, salt: salt, rounds: rounds), salt: salt, b: b, secret: draw(64))
            password = ""; numbers = s
            var p = Out(); p.long(s.a); p.short(s.proof); p.long(options); p.short(draw(16))
            var c = Out(); c.be32(p.b.count); c.raw(p.b)
            out += AppleSRP.frame(2, c.b, filler: 384); state = .proof; return true
        case .proof:
            guard var d = try frame(1024) else { return false }
            guard try payload(&d) else { throw RemoteError("wrong user name or password", refused: true) }
            // The one thing here that tells the Mac from an impostor. What follows in the message is of no use to us.
            guard let s = numbers, constantTimeEqual(try d.short(), s.answer) else { throw RemoteError("the Mac could not prove that it knows this account. Something may be answering in its place") }
            state = .result; return true
        case .result:
            guard buf.count >= 4 else { return false }
            guard buf[..<4].allSatisfy({ $0 == 0 }) else { throw RemoteError("this account may not use Screen Sharing on that Mac", refused: true) }
            loginKey = numbers?.loginKey; numbers = nil; rest = Array(buf[4...]); buf = []; state = .done; return false
        case .done, .failed: return false
        }
    }

    private static let odd = RemoteError("the Mac's login message makes no sense")
    /// A whole message behind its length, or nil until it is there. The length is judged before anything is kept waiting for.
    private func frame(_ most: Int) throws -> In? {
        guard buf.count >= 4 else { return nil }
        var h = In(buf), n = try h.be32(); guard (6...most).contains(n) else { throw AppleSRP.odd }
        guard h.left >= n else { return nil }
        n += 4; defer { buf.removeFirst(n) }; return In(buf, 4, n)
    }
    /// False for the empty message, which is a refusal.
    private func payload(_ d: inout In) throws -> Bool {
        guard try d.be32() == 2 else { throw AppleSRP.odd }
        let c = try d.be16(); if c == 0, d.left == 0 { return false }
        let p = try d.be32(); guard c == p + 4, d.left == p else { throw AppleSRP.odd }; return true
    }
    private static func frame(_ kind: Int, _ content: [UInt8], filler: Int = 0) -> [UInt8] {
        var o = Out(); o.be32(10 + content.count + filler); o.raw([1, 0] + Array("RSA1".utf8)); o.be16(kind); o.be16(content.count); o.raw(content); o.zero(filler); return o.b
    }
}

private extension Out {
    mutating func be32(_ v: Int) { be16(v >> 16); be16(v) }
    mutating func long(_ x: [UInt8]) { be16(x.count); raw(x) }
    mutating func short(_ x: [UInt8]) { u8(x.count); raw(x) }
}
private extension In {
    mutating func be32() throws -> Int { let a = try be16(); return a << 16 | (try be16()) }
    mutating func long() throws -> [UInt8] { try take(try be16()) }
    mutating func short() throws -> [UInt8] { try take(try u8()) }
}
