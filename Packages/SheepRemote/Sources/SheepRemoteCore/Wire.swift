import Foundation

/// Why a remote desktop ended. `refused` = the far end turned the login down, so asking again makes sense.
public struct RemoteError: Error, CustomStringConvertible, Sendable {
    public let description: String, refused: Bool
    public init(_ s: String, refused: Bool = false) { description = s; self.refused = refused }
}
typealias RDPError = RemoteError
typealias RFBError = RemoteError

struct Out {
    var b: [UInt8] = []
    init(_ b: [UInt8] = []) { self.b = b }
    mutating func u8(_ v: Int) { b.append(UInt8(truncatingIfNeeded: v)) }
    mutating func le16(_ v: Int) { u8(v); u8(v >> 8) }
    mutating func le32(_ v: Int) { le16(v); le16(v >> 16) }
    mutating func be16(_ v: Int) { u8(v >> 8); u8(v) }
    mutating func raw(_ x: [UInt8]) { b += x }
    mutating func zero(_ n: Int) { b += repeatElement(0, count: n) }
    /// UTF-16LE in a fixed field, always null-terminated.
    mutating func fixed(_ s: String, _ size: Int) { let u = Array(utf16(s).prefix(size - 2)); b += u; zero(size - u.count) }
}
func utf16(_ s: String) -> [UInt8] { s.utf16.flatMap { [UInt8($0 & 255), UInt8($0 >> 8)] } }

/// Every read is checked; hostile lengths throw instead of trapping.
struct In {
    let b: [UInt8]; var at: Int; let end: Int
    init(_ b: [UInt8]) { self.b = b; at = 0; end = b.count }
    init(_ b: [UInt8], _ from: Int, _ to: Int) { self.b = b; at = from; end = to }
    var left: Int { end - at }
    mutating func need(_ n: Int) throws { if n < 0 || left < n { throw RDPError("message cut short") } }
    mutating func u8() throws -> Int { try need(1); at += 1; return Int(b[at - 1]) }
    mutating func le16() throws -> Int { let a = try u8(); return a | (try u8()) << 8 }
    mutating func le32() throws -> Int { let a = try le16(); return a | (try le16()) << 16 }
    mutating func be16() throws -> Int { let a = try u8(); return a << 8 | (try u8()) }
    mutating func skip(_ n: Int) throws { try need(n); at += n }
    mutating func take(_ n: Int) throws -> [UInt8] { try need(n); at += n; return Array(b[(at - n)..<at]) }
    mutating func sub(_ n: Int) throws -> In { try need(n); at += n; return In(b, at - n, at) }
    /// DER / BER length.
    mutating func derLength() throws -> Int {
        let f = try u8(); if f < 128 { return f }; let n = f & 127; guard n >= 1, n <= 3 else { throw RDPError("length") }
        var v = 0; for _ in 0..<n { v = v << 8 | (try u8()) }; return v
    }
    mutating func der(_ tag: Int) throws -> In { guard try u8() == tag else { throw RDPError("unexpected tag") }; return try sub(try derLength()) }
}
func der(_ tag: Int, _ c: [UInt8]) -> [UInt8] {
    var o = Out([UInt8(tag)])
    if c.count < 128 { o.u8(c.count) } else if c.count < 256 { o.u8(0x81); o.u8(c.count) } else if c.count < 65536 { o.u8(0x82); o.be16(c.count) } else { o.u8(0x83); o.u8(c.count >> 16); o.be16(c.count) }
    return o.b + c
}
