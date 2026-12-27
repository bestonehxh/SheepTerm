import Foundation
import SheepSSH
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// The encrypted stream of a Mac session: U16 size, then AES-128-CBC over { U16 count, content, filler, SHA-1 of a counter and
/// all before }. One key for both directions, one unbroken CBC chain and one counter for each. The digest has no key of its
/// own, so this is good privacy but not TLS.
enum AppleRecords {
    /// The most one record of ours carries.
    static let largest = 65_498
    struct Keys: Equatable { let key: [UInt8], iv: [UInt8] }
    /// From the 36 bytes of a key change (encoding 1103): U32 1, then key and start block, each wrapped with the login key.
    static func keys(change: [UInt8], loginKey: [UInt8]) throws -> Keys {
        guard change.count == 36, loginKey.count == 16, change[..<4].elementsEqual([0, 0, 0, 1]) else { throw RemoteError("the Mac's session key makes no sense") }
        // One block of CBC from a zero start is that block in ECB.
        func block(_ at: Int) throws -> [UInt8] { try BlockCipherStream(mode: .cbcDecrypt, key: loginKey, iv: [UInt8](repeating: 0, count: 16)).process(Array(change[at..<at + 16])) }
        return Keys(key: try block(4), iv: try block(20))
    }
    fileprivate static func digest(_ counter: UInt32, _ d: UnsafeRawBufferPointer) -> [UInt8] {
        var h = Insecure.SHA1(); withUnsafeBytes(of: counter.bigEndian) { h.update(bufferPointer: $0) }; h.update(bufferPointer: d); return Array(h.finalize())
    }

    final class Sealer {
        private var cbc: BlockCipherStream, counter: UInt32 = 0
        private let filler: (Int) -> [UInt8]
        init(_ k: Keys, filler: @escaping (Int) -> [UInt8] = random) throws { cbc = try BlockCipherStream(mode: .cbcEncrypt, key: k.key, iv: k.iv); self.filler = filler }
        /// From the next record on.
        func change(to k: Keys) throws { cbc = try BlockCipherStream(mode: .cbcEncrypt, key: k.key, iv: k.iv); counter = 0 }
        /// One message, one record; only what does not fit is spread over several.
        func seal(_ content: [UInt8]) throws -> [UInt8] {
            var o = Out(); o.b.reserveCapacity(content.count + (content.count / largest + 1) * 40)
            for at in stride(from: 0, to: content.count, by: largest) {
                let part = content[at..<min(at + largest, content.count)], fill = (16 - (part.count + 22) % 16) % 16
                var d = Out(); d.b.reserveCapacity(part.count + fill + 22); d.be16(part.count); d.b += part; d.raw(filler(fill))
                d.raw(d.b.withUnsafeBytes { digest(counter, $0) }); counter &+= 1
                o.be16(d.b.count); o.raw(try cbc.process(d.b))
            }
            return o.b
        }
    }

    final class Opener {
        private var cbc: BlockCipherStream, counter: UInt32 = 0, head: [UInt8] = [], body: [UInt8] = [], size = 0, failed: Error?
        /// Records that passed the check since the start. The session may be believed once this is not 0.
        private(set) var opened = 0
        init(_ k: Keys) throws { cbc = try BlockCipherStream(mode: .cbcDecrypt, key: k.key, iv: k.iv) }
        /// From the next record on. Call it from `each` when the content brings a new key, or the records behind it are lost.
        func change(to k: Keys) throws { cbc = try BlockCipherStream(mode: .cbcDecrypt, key: k.key, iv: k.iv); counter = 0 }
        /// Takes all of `d`, cut anywhere, and hands over the content record by record. Holds at most one unfinished record.
        /// An error is final, one thrown by `each` too: behind it nothing can be decrypted any more.
        func open(_ d: UnsafeBufferPointer<UInt8>, _ each: ([UInt8]) throws -> Void) throws {
            if let failed { throw failed }
            do { try run(d, each) } catch { failed = error; head = []; body = []; throw error }
        }
        func open(_ d: [UInt8], _ each: ([UInt8]) throws -> Void) throws { try d.withUnsafeBufferPointer { try open($0, each) } }

        private func run(_ d: UnsafeBufferPointer<UInt8>, _ each: ([UInt8]) throws -> Void) throws {
            var at = 0
            while at < d.count {
                if size == 0 {
                    head.append(d[at]); at += 1; guard head.count == 2 else { continue }
                    let n = Int(head[0]) << 8 | Int(head[1]); head = []
                    guard n >= 32, n % 16 == 0 else { throw RemoteError("the Mac sent an encrypted record of a wrong size") }
                    size = n; body.reserveCapacity(n); continue
                }
                let n = min(size - body.count, d.count - at); body.append(contentsOf: UnsafeBufferPointer(rebasing: d[at..<at + n])); at += n
                guard body.count == size else { break }
                let p = try cbc.process(body), end = size - 20; body.removeAll(keepingCapacity: true); size = 0
                let ok = p.withUnsafeBytes { constantTimeEqual(digest(counter, UnsafeRawBufferPointer(rebasing: $0[..<end])), $0[end...]) }
                let count = Int(p[0]) << 8 | Int(p[1])
                guard ok, count <= end - 2 else { throw RemoteError("an encrypted record was damaged or changed on the way") }
                counter &+= 1; opened += 1
                if count > 0 { try each(Array(p[2..<2 + count])) }
            }
        }
    }
}
