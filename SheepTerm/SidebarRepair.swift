import AppKit
import os
import SwiftUI

/// The window shows the sidebar the way the app says it is (6.2 (52), a user report: a session opened, the sidebar should
/// have folded, and it stayed — the bar beside it already left room for the traffic lights, the session was drawn too
/// narrow). Read in the app that had it: `sidebarShown` was false and only that one drawing had been missed; the next press
/// on the button drew it right. What made SwiftUI miss it is not known, so the window is looked at after every change, and
/// a change that did not arrive is made again.
@MainActor final class SidebarRepair {
    /// How long after a change the window is looked at (the slide takes 0.15 s), and once more after that: an app that stood
    /// still meanwhile comes to the first look before the slide.
    static let delay = 0.5
    /// A window that still disagrees after this many is left alone.
    nonisolated static let most = 2

    enum Look: Equatable { case fine, again, later }
    /// A window nobody sees may be drawn late, that is no fault.
    nonisolated static func look(shown: Bool, drawn: Bool, visible: Bool, mayHide: Bool, tries: Int) -> Look {
        guard drawn != shown, tries < most else { return .fine }
        return visible && mayHide ? .again : .later
    }

    /// The sidebar is in a window.
    var drawn: () -> Bool = { SidebarMark.views.allObjects.contains { $0.window != nil } }
    var visible: () -> Bool = { NSApp.windows.contains { isMainTerminalWindow($0) && $0.occlusionState.contains(.visible) } }
    private(set) var repairs = 0

    private weak var model: AppModel?
    private var pending: DispatchWorkItem?
    private var tries = 0, repairing = false, waits = false, doubted = false
    private var seen: NSObjectProtocol?

    init(_ model: AppModel) {
        self.model = model
        seen = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self, self.waits { self.schedule() } }
        }
    }

    /// From `sidebarShown`, on every change.
    func changed() {
        if !repairing { tries = 0 }
        doubted = false
        schedule()
    }

    private func schedule() {
        waits = false
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.check() }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.delay, execute: work)
    }

    private func check() {
        guard let model else { return }
        switch Self.look(shown: model.sidebarShown, drawn: drawn(), visible: visible(), mayHide: model.sidebarMayHide, tries: tries) {
        case .fine: doubted = false
        case .later: waits = true; doubted = false
        case .again where !doubted: doubted = true; schedule()
        case .again:
            doubted = false
            tries += 1; repairs += 1
            let want = model.sidebarShown
            Logger(subsystem: "Bestchaan.SheepTerm", category: "sidebar").notice("sidebar not drawn as \(want ? "open" : "closed", privacy: .public): made again")
            // To what the window shows, and back a turn later: a change SwiftUI has seen neither half of.
            repairing = true; model.sidebarShown = !want; repairing = false
            DispatchQueue.main.async { [weak self, weak model] in
                guard let self, let model, model.sidebarShown != want else { return }
                repairing = true; model.sidebarShown = want; repairing = false
            }
        }
    }
}

/// An empty view behind the sidebar: whether AppKit has the sidebar in the window, whatever SwiftUI was told.
struct SidebarMark: NSViewRepresentable {
    static let views = NSHashTable<NSView>.weakObjects()
    func makeNSView(context: Context) -> NSView { let view = NSView(); Self.views.add(view); return view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}
