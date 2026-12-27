import Foundation
import SheepSSH

/// The two VNC logins that carry a password. Neither encrypts the session after it.
enum VNCAuth {
    /// Security type 2: DES of the server's 16 bytes, keyed by the first eight password bytes with their bits mirrored.
    static func response(password: String, challenge: [UInt8]) -> [UInt8] {
        var key = [UInt8](repeating: 0, count: 8)
        for (i, b) in (password.data(using: .isoLatin1) ?? Data(password.utf8)).prefix(8).enumerated() { key[i] = (0..<8).reduce(0) { $0 | (b >> $1 & 1) << (7 - $1) } }
        return DES.encrypt(key: key, challenge)
    }
    /// Security type 30, what macOS Screen Sharing offers: Diffie-Hellman, then the name and password under AES-128.
    static func apple(user: String, password: String, generator: [UInt8], prime: [UInt8], server: [UInt8], secret: [UInt8]? = nil) throws -> [UInt8] {
        try AppleDH(generator: generator, prime: prime, server: server).reply(user: user, password: password, secret: secret ?? random(32)).bytes
    }
}

/// The Mac's half of login 30, big-endian, checked before the user is asked for anything. The Mac proves nothing in this
/// login: whoever stands in the middle reads the password. The checks only keep a bystander from reading it too.
struct AppleDH {
    private let field: MontgomeryContext, g: BigUInt, y: BigUInt, size: Int
    /// Old Macs send 128 bytes, present ones 512.
    init(generator: [UInt8], prime: [UInt8], server: [UInt8]) throws {
        guard (128...512).contains(prime.count), server.count == prime.count, generator.count <= prime.count else { throw RFBError("login key size") }
        let p = BigUInt(bigEndian: prime), one = BigUInt(1); g = BigUInt(bigEndian: generator); y = BigUInt(bigEndian: server); size = prime.count
        guard p.bitWidth >= 1024, let f = MontgomeryContext(modulus: p) else { throw RFBError("login key size") }
        guard g > one, g < p - one, y > one, y < p - one else { throw RFBError("the Mac sent an unsafe login key") }
        field = f
    }
    /// `key` is the login key an encrypted session would start from.
    func reply(user: String, password: String, secret: [UInt8] = random(32)) -> (bytes: [UInt8], key: [UInt8]) {
        let x = BigUInt(bigEndian: secret)
        func pow(_ b: BigUInt) -> [UInt8] { field.pow(b, secretExponent: x, exponentBits: secret.count * 8).bigEndianBytes(count: size) }
        func text(_ s: String) -> [UInt8] { let b = Array(s.utf8.prefix(63)) + [0]; return b + random(64 - b.count) }
        let key = md5(pow(y))
        return (AES128.encrypt(key: key, text(user) + text(password)) + pow(g), key)
    }
}
