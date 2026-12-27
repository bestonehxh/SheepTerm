import Foundation

/// NTLMv2, client side (MS-NLMP). v1 and LM are never offered or accepted.
final class NTLM {
    static let flags = 0xE208_8235 // UNICODE|TARGET|SIGN|SEAL|NTLM|ALWAYS_SIGN|ESS|VERSION|128|KEY_EXCH|56, + TARGET_INFO on reply
    static let version: [UInt8] = [10, 0, 0x61, 0x58, 0, 0, 0, 15]
    /// Character for character: Windows leaves ß alone where Swift makes it SS.
    static func upper(_ s: String) -> String { String(String.UnicodeScalarView(s.unicodeScalars.map { u in let m = u.properties.uppercaseMapping.unicodeScalars; return m.count == 1 ? m.first! : u })) }
    static func ntowfv2(_ password: String, _ user: String, _ domain: String) -> [UInt8] { hmacMD5(md4(utf16(password)), utf16(upper(user) + domain)) }

    let user, password, domain, host: String
    private var nego: [UInt8] = []
    private(set) var exported: [UInt8] = []
    private var sealOut: RC4?, sealIn: RC4?, signOut: [UInt8] = [], signIn: [UInt8] = [], seqOut = 0, seqIn = 0
    init(user: String, password: String, domain: String, host: String) { self.user = user; self.password = password; self.domain = domain; self.host = host }

    func negotiate() -> [UInt8] {
        var o = Out(Array("NTLMSSP\0".utf8)); o.le32(1); o.le32(NTLM.flags & ~0x0080_0000); o.zero(16); o.raw(NTLM.version); nego = o.b; return nego
    }

    /// `random*` / `time` are parameters so the published example can be replayed.
    func authenticate(_ challenge: [UInt8], clientChallenge: [UInt8] = random(8), sessionKey: [UInt8] = random(16), time: [UInt8]? = nil, workstation: String = "", example: Bool = false) throws -> [UInt8] {
        var r = In(challenge)
        guard try r.take(8) == Array("NTLMSSP\0".utf8), try r.le32() == 2 else { throw RDPError("NTLM: not a challenge") }
        try r.skip(8); let serverFlags = try r.le32(), sc = try r.take(8); try r.skip(8)
        let infoLen = try r.le16(); _ = try r.le16(); let infoAt = try r.le32()
        let need = 0x0008_0000 | 0x2000_0000 | 0x4000_0000 | 0x20 | 0x10 | 1
        guard serverFlags & need == need else { throw RDPError("NTLM: the server does not offer signed, sealed, 128-bit NTLMv2") }
        guard infoAt >= 0, infoAt + infoLen <= challenge.count else { throw RDPError("NTLM: target info") }
        let raw = Array(challenge[infoAt..<(infoAt + infoLen)])
        var av = In(raw), pairs = Out(), stamp: [UInt8]?
        while av.left >= 4 { let id = try av.le16(), n = try av.le16(); if id == 0 { break }; let v = try av.take(n); if id == 7 { stamp = v }; if id != 6 && id != 9 && id != 10 { pairs.le16(id); pairs.le16(n); pairs.raw(v) } }
        let mic = stamp != nil && !example
        if mic { pairs.le16(6); pairs.le16(4); pairs.le32(2) }
        if !example { let spn = utf16("TERMSRV/" + host); pairs.le16(9); pairs.le16(spn.count); pairs.raw(spn); pairs.le16(10); pairs.le16(16); pairs.zero(16) }
        pairs.zero(4)

        let key = NTLM.ntowfv2(password, user, domain)
        let now = time ?? stamp ?? { let t = UInt64((Date().timeIntervalSince1970 + 11_644_473_600) * 1e7); return (0..<8).map { UInt8(t >> (8 * $0) & 255) } }()
        var temp = Out([1, 1, 0, 0, 0, 0, 0, 0]); temp.raw(now); temp.raw(clientChallenge); temp.zero(4); temp.raw(pairs.b); temp.zero(4)
        let proof = hmacMD5(key, sc + temp.b), nt = proof + temp.b
        let lm = mic ? [UInt8](repeating: 0, count: 24) : hmacMD5(key, sc + clientChallenge) + clientChallenge
        let base = hmacMD5(key, proof); exported = sessionKey
        let enc = RC4(base).run(sessionKey)

        let head = 64 + 8 + (example ? 0 : 16)
        var o = Out(Array("NTLMSSP\0".utf8)); o.le32(3)
        let dom = utf16(domain), usr = utf16(user), ws = utf16(workstation)
        let a0 = head, a1 = a0 + dom.count, a2 = a1 + usr.count, a3 = a2 + ws.count, a4 = a3 + lm.count, a5 = a4 + nt.count
        for (n, at) in [(lm.count, a3), (nt.count, a4), (dom.count, a0), (usr.count, a1), (ws.count, a2), (enc.count, a5)] { o.le16(n); o.le16(n); o.le32(at) }
        o.le32(NTLM.flags & serverFlags | 0x0080_0000); o.raw(NTLM.version)
        if !example { o.zero(16) }
        o.raw(dom); o.raw(usr); o.raw(ws); o.raw(lm); o.raw(nt); o.raw(enc)
        if mic { o.b.replaceSubrange(72..<88, with: hmacMD5(sessionKey, nego + challenge + o.b)) }
        func k(_ s: String) -> [UInt8] { md5(sessionKey + Array(s.utf8) + [0]) }
        signOut = k("session key to client-to-server signing key magic constant"); signIn = k("session key to server-to-client signing key magic constant")
        sealOut = RC4(k("session key to client-to-server sealing key magic constant")); sealIn = RC4(k("session key to server-to-client sealing key magic constant"))
        return o.b
    }
    func wrap(_ m: [UInt8]) -> [UInt8] {
        var s = Out(); s.le32(seqOut); seqOut += 1
        let data = sealOut!.run(m), sum = sealOut!.run(Array(hmacMD5(signOut, s.b + m)[..<8]))
        return [1, 0, 0, 0] + sum + s.b + data
    }
    func unwrap(_ b: [UInt8]) throws -> [UInt8] {
        guard b.count >= 16 else { throw RDPError("NTLM: short") }
        var s = Out(); s.le32(seqIn); seqIn += 1
        let m = sealIn!.run(Array(b[16...])), sum = sealIn!.run(Array(hmacMD5(signIn, s.b + m)[..<8]))
        var bad: UInt8 = 0; for (x, y) in zip([1, 0, 0, 0] + sum + s.b, b[..<16]) { bad |= x ^ y }
        guard bad == 0 else { throw RDPError("NTLM: bad signature") }
        return m
    }
}

/// CredSSP (MS-CSSP) version 6, NTLM inside, over an already open TLS connection.
final class CredSSP {
    let ntlm: NTLM; private let publicKey: [UInt8]; private var nonce = random(32), step = 0, version = 6
    init(_ n: NTLM, publicKey: [UInt8]) { ntlm = n; self.publicKey = publicKey }
    private func request(token: [UInt8]? = nil, auth: [UInt8]? = nil, key: [UInt8]? = nil) -> [UInt8] {
        var c = der(0xA0, der(2, [6]))
        if let token { c += der(0xA1, der(0x30, der(0x30, der(0xA0, der(4, token))))) }
        if let auth { c += der(0xA2, der(4, auth)) }
        if let key { c += der(0xA3, der(4, key)); c += der(0xA5, der(4, nonce)) }
        return der(0x30, c)
    }
    func start() -> [UInt8] { request(token: ntlm.negotiate()) }
    /// Returns the reply; `done` once the credentials have been handed over.
    func receive(_ m: [UInt8]) throws -> (send: [UInt8], done: Bool) {
        var top = In(m), s = try top.der(0x30), token: [UInt8]?, key: [UInt8]?
        while s.left > 0 {
            let tag = Int(s.b[s.at]); var f = try s.der(tag)
            switch tag {
            case 0xA0: var i = try f.der(2); var v = 0; while i.left > 0 { v = v << 8 | (try i.u8()); if v > 1 << 32 { throw RDPError("CredSSP: version") } }; version = min(6, v)
            case 0xA1: var a = try f.der(0x30), b = try a.der(0x30), c = try b.der(0xA0), d = try c.der(4); token = try d.take(d.left)
            case 0xA3: var d = try f.der(4); key = try d.take(d.left)
            case 0xA4: var i = try f.der(2); var v: UInt32 = 0; while i.left > 0 { v = v << 8 | UInt32(try i.u8()) }; throw RDPError(CredSSP.reason(v), refused: [0xC000006D, 0xC000006A, 0xC0000064, 0x8009_030C].contains(v))
            default: break
            }
        }
        if step == 0 {
            guard let token else { throw RDPError("CredSSP: no challenge") }
            let a = try ntlm.authenticate(token); step = 1
            // Before version 5 the bare key is signed, and what is signed can be passed on (CVE-2018-0886). Windows refuses those servers too.
            guard version >= 5 else { throw RDPError("the server needs a Windows security update (CredSSP version \(version))") }
            let bind = sha256(Array("CredSSP Client-To-Server Binding Hash\0".utf8) + nonce + publicKey)
            return (request(token: a, key: ntlm.wrap(bind)), false)
        }
        // The server proves it owns the TLS key it showed us before it gets the password.
        guard step == 1, let key else { throw RDPError("CredSSP: no key confirmation") }
        let want = sha256(Array("CredSSP Server-To-Client Binding Hash\0".utf8) + nonce + publicKey)
        guard try ntlm.unwrap(key) == want else { throw RDPError("CredSSP: the server's key does not match (someone in the middle?)") }
        step = 2
        let creds = der(0x30, der(0xA0, der(4, utf16(ntlm.domain))) + der(0xA1, der(4, utf16(ntlm.user))) + der(0xA2, der(4, utf16(ntlm.password))))
        return (request(auth: ntlm.wrap(der(0x30, der(0xA0, der(2, [1])) + der(0xA1, der(4, creds))))), true)
    }
    static func reason(_ s: UInt32) -> String {
        switch s {
        case 0xC000006D, 0xC000006A, 0xC0000064, 0x8009_030C: "wrong user name or password"; case 0xC0000234: "the account is locked"; case 0xC0000072: "the account is disabled"
        case 0xC0000071, 0xC0000224: "the password has expired"; case 0xC000006E: "the account needs a password, or its hours or limits forbid it"; case 0xC000015B, 0xC000015C: "the account may not log on this way"
        default: "login refused (0x\(String(s, radix: 16)))"
        }
    }
}
