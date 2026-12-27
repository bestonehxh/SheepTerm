import Foundation

public struct Rect: Equatable, Sendable {
    public var x, y, w, h: Int
    public init(_ x: Int, _ y: Int, _ w: Int, _ h: Int) { self.x = x; self.y = y; self.w = w; self.h = h }
    public var area: Int { w * h }
    public func union(_ r: Rect) -> Rect {
        let nx = min(x, r.x), ny = min(y, r.y)
        return Rect(nx, ny, max(x + w, r.x + r.w) - nx, max(y + h, r.y + r.h) - ny)
    }
}

/// What changed, kept to a handful of rectangles so a painter never walks a long list.
public struct Dirty: Sendable {
    public private(set) var rects: [Rect] = []
    public init() {}
    public var isEmpty: Bool { rects.isEmpty }
    public mutating func add(_ r: Rect) {
        guard r.area > 0 else { return }
        for i in rects.indices {
            let u = rects[i].union(r)
            if u.area <= rects[i].area + r.area { rects[i] = u; return }
        }
        rects.append(r)
        if rects.count > 32 { rects = [rects.dropFirst().reduce(rects[0]) { $0.union($1) }] }
    }
    public mutating func add(_ d: Dirty) { for r in d.rects { add(r) } }
    public mutating func clear() { rects.removeAll(keepingCapacity: true) }
}

/// The remote picture, BGRX. Owned by the decoder; the painter reads it under the client's lock.
public final class Framebuffer: @unchecked Sendable {
    public let width, height: Int
    public let px: UnsafeMutablePointer<UInt32>
    public init(width: Int, height: Int) {
        self.width = width; self.height = height
        px = .allocate(capacity: max(1, width * height)); px.initialize(repeating: 0xFF00_0000, count: max(1, width * height))
    }
    deinit { px.deallocate() }
    /// The corner both have: a new size shows the old picture until the far end has painted the new one.
    func take(_ o: Framebuffer) { for y in 0..<min(height, o.height) { memcpy(px + y * width, o.px + y * o.width, min(width, o.width) * 4) } }
    /// Nothing but black: a desktop still being put together, or a sleeping screen.
    public var isBlack: Bool { let n = width * height; var i = 0; while i < n { var any: UInt32 = 0; let e = min(n, i + 4096); while i < e { any |= px[i]; i += 1 }; if any & 0xFF_FFFF != 0 { return false } }; return true }
    @inline(__always) func fill(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ c: UInt32) {
        for j in 0..<h { (px + (y + j) * width + x).update(repeating: c, count: w) }
    }
    func move(from sx: Int, _ sy: Int, to r: Rect) {
        let rows = sy < r.y ? Array((0..<r.h).reversed()) : Array(0..<r.h)
        for j in rows { memmove(px + (r.y + j) * width + r.x, px + (sy + j) * width + sx, r.w * 4) }
    }
}

/// A protocol engine: bytes in, bytes out, and the picture between. RFBClient and RDPClient both are one.
/// Everything but `lock`, `fb`, `dirty` and `takeDirty` belongs to the link's thread.
public protocol RemoteEngine: AnyObject {
    var lock: NSLock { get }
    var fb: Framebuffer { get }
    var dirty: Dirty { get }
    var ready: Bool { get }
    /// Pictures so far.
    var updates: Int { get }
    /// Whether ⌘ stays ⌘ over there (a Mac) or becomes Ctrl.
    var farEnd: KeyPlan.Target { get }
    func takeDirty() -> Dirty

    func feed(_ data: UnsafeBufferPointer<UInt8>) throws
    /// Call until empty; each piece is one write (see RDPClient).
    func takeOutput() -> [UInt8]
    /// The engine stopped for a login: ask, then call `login`.
    var wantsLogin: LoginNeed? { get }
    func login(user: String, password: String)

    func key(_ k: RemoteKey, down: Bool)
    /// Text of the Mac's own layout that is no key of a US keyboard (Thai, é): one UTF-16 unit or scalar at a time.
    func text(_ s: String)
    /// How long the far end needs between two `text` units, in ms.
    var textPace: Int { get }
    func pointer(x: Int, y: Int, buttons: UInt8)
    /// Wheel turns, 120 to a notch; positive = up / left.
    func wheel(x: Int, y: Int, dx: Int, dy: Int)
    /// The far end takes a turn as a trackpad made it (`scroll`), not notches only. Settled before `ready`.
    var takesScroll: Bool { get }
    func scroll(x: Int, y: Int, _ s: Scroll)
    /// The pointer to show over the picture: nil = the Mac's own arrow. `pointerShapes` counts the changes. Read under `lock`.
    var pointerShape: PointerShape? { get }
    var pointerShapes: Int { get }
    /// What the far end proves itself with (lowercase hex SHA-256): nothing secret goes before `trust`.
    var fingerprint: String? { get }
    func trust()
    /// What went wrong in a call that cannot throw: the end of the session.
    var failure: Error? { get }
    /// Someone over there is being asked: no answer is no fault.
    var waitsForPerson: Bool { get }
    func setPaused(_ p: Bool)
    /// Something long is on its way out: call `topUp` each time the last output has left, or it never does.
    var hasMore: Bool { get }
    /// What was offered with a paste has not left yet: the keys must not go before it.
    var offerWaits: Bool { get }
    func topUp()
    /// Pictures since it was told to go on, where that makes it draw its whole screen anew; nil where it sends only what
    /// changed. Read under `lock`.
    var redrawn: Int? { get }
    /// The pane's new size in pixels; an engine that cannot change its screen does nothing.
    func resize(width: Int, height: Int, scale: Int)

    /// The far clipboard holds text we gave it, as far as this side can tell.
    var holdsOurText: Bool { get }
    /// The password has left: a connection that ends after this without coming up may have been turned down without a word.
    var loginSent: Bool { get }
    /// The far end said no to the login; the reason may never follow.
    var loginRefused: Bool { get }

    /// Asked between two messages: a connection that was closed must not finish the work a server heaped up.
    var shouldStop: (() -> Bool)? { get set }

    /// Text copied on the far end.
    var onClipboard: ((String) -> Void)? { get set }
    /// Something was copied on the far end, text or not (a file, a picture); comes before `onClipboard`.
    var onCopied: (() -> Void)? { get set }
    /// Hands the far end the text about to be pasted, then runs `then` (the paste chord) once it can be asked for.
    /// false = it cannot carry this text and `then` never runs: the chord would paste whatever was there before.
    func offerClipboard(_ s: String, then: @escaping () -> Void) -> Bool
    /// The far end has not yet taken the text of the last paste: what is typed after it must wait, or it lands before.
    var holdsTyping: Bool { get }
    /// It never answered: paste anyway and let the typing go on.
    func stopHolding()
}
extension String {
    /// Every line ends in LF. A CR alone ends one too: some Mac programs copy rows that way.
    var plainLines: String { replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n") }
}
extension RemoteEngine {
    public func resize(width: Int, height: Int, scale: Int) {}
    public var redrawn: Int? { nil }
    public var takesScroll: Bool { false }
    public func scroll(x: Int, y: Int, _ s: Scroll) {}
    public var pointerShape: PointerShape? { nil }
    public var pointerShapes: Int { 0 }
    public var fingerprint: String? { nil }
    public func trust() {}
    public var failure: Error? { nil }
    public var waitsForPerson: Bool { false }
    public var hasMore: Bool { false }
    public var offerWaits: Bool { false }
    public func topUp() {}
    public var holdsTyping: Bool { false }
    public func stopHolding() {}
}
/// What a login question needs: a user name as well, or the password alone (VNC).
public enum LoginNeed: Sendable, Equatable { case password, userAndPassword }
