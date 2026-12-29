import AppKit

/// The NSView a SwiftUI control sits on, for whatever opens next to it (a menu, the account card).
/// SwiftUI may replace that view and still update the old one once more: with a single weak reference the box then
/// pointed at the dead view and the control did nothing until the sidebar was rebuilt (the account button after a
/// Google sign-in, 2026-12-29). So the box knows every view it was given, and answers with one that is in a window.
@MainActor
final class MenuAnchorBox {
    private struct Weak { weak var view: NSView? }
    private var known: [Weak] = []

    var view: NSView? {
        let alive = known.compactMap(\.view)
        return alive.last { $0.window != nil && !$0.isHiddenOrHasHiddenAncestor } ?? alive.last { $0.window != nil } ?? alive.last
    }

    func note(_ view: NSView) {
        known.removeAll { $0.view == nil || $0.view === view }
        known.append(Weak(view: view))
    }
}

/// Where the account card rises from: the button, or the window's bottom left corner (where the button is) when its view is not known.
/// A press always opens the card: it is the only place that says what Sync needs.
@MainActor
enum AccountCardPlace {
    /// The button's box in the bottom bar (`SidebarView.bottomBar`), in window coordinates.
    static let usual = NSRect(x: 12, y: 7, width: 26, height: 24)

    static func rect(anchor: NSView?, window: NSWindow) -> NSRect {
        guard let anchor, anchor.window === window else { return usual }
        return anchor.convert(anchor.bounds, to: nil)
    }

    static func window(anchor: NSView?, main: NSWindow?, all: [NSWindow]) -> NSWindow? {
        anchor?.window ?? main ?? all.first { $0.isVisible && $0.canBecomeMain && !($0 is NSPanel) }
    }
}
