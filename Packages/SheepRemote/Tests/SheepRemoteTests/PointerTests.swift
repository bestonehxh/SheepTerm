import AppKit
import XCTest
@testable import SheepRemote
@testable import SheepRemoteCore

/// The far end's pointer: the forms RDP sends, and what the Mac makes of them.
final class PointerTests: XCTestCase {
    /// 2 x 2, bottom row first on the wire but for one bit a pixel: rows are given top down here.
    func shape(_ bpp: Int, _ rows: [[UInt8]], mask: [[UInt8]]) -> PointerShape? { Pointers.picture(2, 2, 1, 0, bpp, (bpp == 1 ? rows : rows.reversed()).flatMap { $0 }, (bpp == 1 ? mask : mask.reversed()).flatMap { $0 }) }
    func testDepths() {
        let see: [[UInt8]] = [[0, 0], [0x40, 0]]                                 // all but the lower right one
        let want: [UInt8] = [255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 0, 0, 0, 0]
        XCTAssertEqual(shape(24, [[255, 0, 0, 0, 255, 0], [0, 0, 255, 0, 0, 0]], mask: see)?.pixels, want)
        XCTAssertEqual(shape(32, [[255, 0, 0, 0, 0, 255, 0, 0], [0, 0, 255, 0, 0, 0, 0, 0]], mask: see)?.pixels, want, "no opacity: the mask")
        XCTAssertEqual(shape(16, [[0x1F, 0, 0xE0, 0x07], [0, 0xF8, 0, 0]], mask: see)?.pixels, want)
        XCTAssertEqual(shape(32, [[255, 0, 0, 128, 0, 0, 0, 0], [0, 0, 0, 0, 0, 0, 0, 0]], mask: [[0, 0], [0, 0]])?.pixels.prefix(4), [128, 0, 0, 128], "colours times opacity")
        XCTAssertEqual(shape(1, [[0x80, 0], [0, 0]], mask: [[0, 0], [0, 0]])?.pixels, [255, 255, 255, 255, 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255])
        XCTAssertNil(shape(8, [[0, 0], [0, 0]], mask: see)); XCTAssertNil(Pointers.picture(2, 2, 0, 0, 24, [1, 2, 3], [])); XCTAssertNil(Pointers.picture(0, 0, 0, 0, 24, [], []))
    }
    /// Windows sends its one-bit pointers top row first, colours and mask alike; a row of colours is 2 bytes there, 4 in the document.
    func testOneBitPointersAreNotUpsideDown() {
        func rows(_ s: PointerShape?) -> [[UInt8]]? { s.map { s in (0..<s.height).map { y in (0..<s.width).map { x in let i = (y * s.width + x) * 4; return s.pixels[i + 3] == 0 ? 0 : s.pixels[i] == 0 ? 1 : 2 } } } }
        // White above, black in the middle, nothing below; 17 wide = 3 bytes, so 4 on the wire.
        let see: [UInt8] = [0, 0, 0, 0] + [0, 0, 0, 0] + [0xFF, 0xFF, 0x80, 0], white: [UInt8] = [0xFF, 0xFF, 0x80, 0] + [UInt8](repeating: 0, count: 8), want = [[UInt8](repeating: 2, count: 17), [UInt8](repeating: 1, count: 17), [UInt8](repeating: 0, count: 17)]
        XCTAssertEqual(rows(Pointers.picture(17, 3, 0, 0, 1, white, see)), want)
        // 8 wide: 2 bytes a row from Windows, 4 by the document.
        let small: [UInt8] = [0, 0, 0, 0, 0xFF, 0], w8 = want.map { Array($0.prefix(8)) }
        XCTAssertEqual(rows(Pointers.picture(8, 3, 0, 0, 1, [0xFF, 0, 0, 0, 0, 0], small)), w8); XCTAssertEqual(rows(Pointers.picture(8, 3, 0, 0, 1, [0xFF, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0], small)), w8)
    }
    /// The text bar turns what is under it around: here black with a white edge.
    func testInvertedPixelsShowOnAnyGround() {
        let row: [UInt8] = [0, 0, 0, 255, 255, 255, 0, 0, 0, 0], s = Pointers.picture(3, 1, 1, 0, 24, row, [0xE0, 0]); XCTAssertEqual(s?.pixels, [255, 255, 255, 255, 0, 0, 0, 255, 255, 255, 255, 255])
    }
    func testFromTheWire() throws {
        let c = try RemoteTests().session()
        func fast(_ type: UInt8, _ b: [UInt8]) throws { let n = b.count + 6; try ([0, 0x80 | UInt8(n >> 8), UInt8(n & 255), type, UInt8(b.count & 255), UInt8(b.count >> 8)] + b).withUnsafeBufferPointer { try c.feed($0) } }
        let body: [UInt8] = [3, 0, 1, 0, 0, 0, 2, 0, 2, 0, 4, 0, 16, 0] + [UInt8](repeating: 200, count: 16) + [0, 0, 0, 0]
        try fast(11, [32, 0] + body); let s = try XCTUnwrap(c.pointerShape); XCTAssertEqual([s.width, s.height, s.hotX, s.hotY], [2, 2, 1, 0]); XCTAssertEqual(c.pointerShapes, 1)
        try fast(5, []); XCTAssertEqual(c.pointerShape?.width, 0, "none"); try fast(10, [3, 0]); XCTAssertEqual(c.pointerShape, s, "from the cache")
        try fast(6, []); XCTAssertNil(c.pointerShape, "the arrow"); try fast(8, [1, 0, 1, 0]); XCTAssertEqual(c.pointerShapes, 4, "a moved pointer is no new shape")
        XCTAssertThrowsError(try fast(11, [32, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0]))
    }
    @MainActor func testTheMacsCursor() {
        let s = PointerShape(width: 32, height: 16, hotX: 8, hotY: 4, pixels: [UInt8](repeating: 255, count: 32 * 16 * 4)), c = RemoteDesktopView.cursor(s, scale: 0.5, colours: CGColorSpace(name: CGColorSpace.sRGB)!)
        XCTAssertEqual(c.image.size, NSSize(width: 16, height: 8)); XCTAssertEqual(c.hotSpot, NSPoint(x: 4, y: 2)); let n = RemoteDesktopView.cursor(nil, scale: 1, colours: CGColorSpace(name: CGColorSpace.sRGB)!); XCTAssertEqual(n.hotSpot, NSCursor.arrow.hotSpot); XCTAssertEqual(n.image.size, NSCursor.arrow.image.size)
        XCTAssertEqual(RemoteDesktopView.cursor(PointerShape(width: 0, height: 0, hotX: 0, hotY: 0, pixels: []), scale: 1, colours: CGColorSpace(name: CGColorSpace.sRGB)!).image.size.width, 1)
    }
    func testScrollPhases() {
        XCTAssertEqual([NSEvent.Phase.began, .changed, .ended, .cancelled, .mayBegin, []].map(RemoteDesktopView.phase), [1, 2, 4, 8, 128, 0]); XCTAssertEqual([NSEvent.Phase.began, .changed, .ended, []].map(RemoteDesktopView.momentum), [1, 2, 3, 0])
    }
}
