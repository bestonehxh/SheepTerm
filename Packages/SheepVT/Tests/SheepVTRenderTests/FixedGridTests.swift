import AppKit
import Testing
@testable import SheepVTRender

/// A fixed grid keeps its size, whatever the view's.
@Suite struct FixedGridTests {
    @Test func theGridStaysAndTheTextShrinksToFit() {
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 800, height: 480))
        var sizes: [String] = []
        view.onGrid = { sizes.append("\($0)x\($1)") }
        let grid = { "\(view.cols)x\(view.rows)" }
        let before = grid(), cell = Double(view.cellWidth)
        view.fixedGrid = (200, 60)
        #expect(grid() == "200x60")
        #expect(sizes.joined(separator: " ") == "200x60")
        #expect(Double(view.cellWidth) * 200 <= 800)
        #expect(Double(view.cellHeight) * 60 <= 480)
        view.setFrameSize(NSSize(width: 4000, height: 2400))
        #expect(grid() == "200x60")
        #expect(Double(view.cellWidth) == cell)              // never larger than the user's own size
        view.setFrameSize(NSSize(width: 400, height: 240))
        #expect(grid() == "200x60")
        #expect(sizes.joined(separator: " ") == "200x60")
        view.fixedGrid = nil
        view.setFrameSize(NSSize(width: 800, height: 480))
        #expect(grid() == before)
        #expect(Double(view.cellWidth) == cell)
    }
}
