import CryptoKit
import Foundation
import Security

/// TLS over byte queues (SecureTransport), so it runs over a socket or an SSH channel alike.
/// The handshake stops at the server's certificate and goes on only after `trust()`.
final class MemoryTLS {
    private final class Q { var i: [UInt8] = [], at = 0, o: [UInt8] = [] }
    private let q = Q(), ctx = SSLCreateContext(nil, .clientSide, .streamType)!
    private(set) var up = false, publicKey: [UInt8] = [], fingerprint = "", waiting = false
    init() {
        SSLSetIOFuncs(ctx, { c, d, n in
            let q = Unmanaged<Q>.fromOpaque(c).takeUnretainedValue(), want = n.pointee, k = min(want, q.i.count - q.at)
            q.i.withUnsafeBytes { if k > 0 { memcpy(d, $0.baseAddress! + q.at, k) } }; q.at += k; n.pointee = k
            if q.at == q.i.count { q.i.removeAll(keepingCapacity: true); q.at = 0 }
            return k < want ? errSSLWouldBlock : noErr
        }, { c, d, n in Unmanaged<Q>.fromOpaque(c).takeUnretainedValue().o += UnsafeRawBufferPointer(start: d, count: n.pointee); return noErr })
        SSLSetConnection(ctx, Unmanaged.passUnretained(q).toOpaque())
        SSLSetSessionOption(ctx, .breakOnServerAuth, true); SSLSetProtocolVersionMin(ctx, .tlsProtocol12)
    }
    deinit { SSLClose(ctx) }
    func receive(_ b: UnsafeBufferPointer<UInt8>) throws {
        q.i.append(contentsOf: b)
        // Nothing is due from the server while the user looks at its certificate.
        if waiting, q.i.count > 1 << 20 { throw RemoteError("the server sent data nobody asked for") }
    }
    func takeOutput() -> [UInt8] { defer { q.o = [] }; return q.o }
    func trust() { waiting = false }
    func handshake() throws {
        while !up, !waiting {
            switch SSLHandshake(ctx) {
            case noErr: up = true
            case errSSLWouldBlock: return
            case errSSLPeerAuthCompleted:
                var t: SecTrust?; SSLCopyPeerTrust(ctx, &t)
                guard let t, let c = (SecTrustCopyCertificateChain(t) as? [SecCertificate])?.first, let k = SecCertificateCopyKey(c), let d = SecKeyCopyExternalRepresentation(k, nil) else { throw RemoteError("the server sent no usable certificate") }
                publicKey = Array(d as Data); fingerprint = SHA256.hash(data: SecCertificateCopyData(c) as Data).map { String(format: "%02x", $0) }.joined()
                waiting = true
            case errSSLClosedAbort, errSSLClosedNoNotify, errSSLClosedGraceful: throw RemoteError("the server closed the connection")
            case let e: throw RemoteError("TLS failed (\(e))")
            }
        }
    }
    /// 0 = nothing more for now.
    func read(_ into: UnsafeMutablePointer<UInt8>, _ cap: Int) throws -> Int {
        var n = 0; let rc = SSLRead(ctx, into, cap, &n)
        if n == 0, rc != noErr, rc != errSSLWouldBlock { throw RemoteError([errSSLClosedGraceful, errSSLClosedNoNotify, errSSLClosedAbort].contains(rc) ? "the server closed the connection" : "TLS failed (\(rc))") }
        return n
    }
    func write(_ b: [UInt8]) { var n = 0; SSLWrite(ctx, b, b.count, &n) }
}
