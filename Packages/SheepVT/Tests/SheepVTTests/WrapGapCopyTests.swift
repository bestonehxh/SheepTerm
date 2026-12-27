import Testing
@testable import SheepVT

// 6.2 (15): a wide character that wraps leaves one empty cell at the end of
// the row above it. It is not a space: copy, the AI panel's lines and search
// must all read the same text.
struct WrapGapCopyTests {
    @Test func theGapBeforeAWrappedWideCharacterIsNotText() {
        let t = Terminal(cols: 4, rows: 4, scrollback: 10)
        t.feed("abc中文字\r\nzz")
        let sel = Selection(terminal: t)
        sel.selectAll()
        #expect(sel.text().hasPrefix("abc中文字\nzz"))
        #expect(t.logicalLines() == ["abc中文字", "zz"])
        #expect(t.logicalTail().lines == ["abc中文字", "zz"])
    }

    @Test func aTypedSpaceAtTheEdgeStays() {
        let t = Terminal(cols: 4, rows: 4, scrollback: 10)
        t.feed("ab  cd")
        let sel = Selection(terminal: t)
        sel.selectAll()
        #expect(sel.text().hasPrefix("ab  cd"))
        #expect(t.logicalLines() == ["ab  cd"])
        let u = Terminal(cols: 4, rows: 4, scrollback: 10)
        u.feed("abc 中")
        #expect(u.logicalLines() == ["abc 中"])
    }
}
