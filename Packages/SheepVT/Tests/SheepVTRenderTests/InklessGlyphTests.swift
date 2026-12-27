import Testing
import AppKit
import Metal
@testable import SheepVTRender

// 6.2 (15): clusters that draw nothing never fill the atlas, so nothing ever
// cleared them; a device could grow the cache for as long as the app ran.
@Suite struct InklessGlyphTests {
    @Test func inklessClustersAreBounded() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let ctx = try RenderContext(device: device)
        let fonts = FontSet(font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular), scale: 2)
        ctx.glyphCache.use(fontSet: fonts, key: fonts.key(smoothing: false))
        #expect(ctx.glyphCache.glyph("A", bold: false, italic: false) != nil)
        let selectors = (0xFE00...0xFE0F).map { Unicode.Scalar($0)! }
        for a in selectors { for b in selectors { for c in selectors { for d in selectors.prefix(3) {
            var s = "\u{2800}"
            for x in [a, b, c, d] { s.unicodeScalars.append(x) }
            _ = ctx.glyphCache.glyph(cluster: s, span: 1, bold: false, italic: false)
        } } } }
        #expect(ctx.glyphCache.entryCount <= GlyphCache.maxInkless + 1)
        let drawn = ctx.glyphCache.rasterised
        #expect(ctx.glyphCache.glyph("A", bold: false, italic: false) != nil)
        #expect(ctx.glyphCache.rasterised == drawn)     // the real glyph was kept
    }
}
