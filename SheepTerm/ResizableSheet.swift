import AppKit
import SwiftUI

extension View {
    /// A sheet that opens at `ideal` and whose edges can be dragged, down to
    /// `min`. SwiftUI's own sheet is fixed at its content's smallest size.
    func resizableSheet(min: CGSize, ideal: CGSize) -> some View {
        frame(minWidth: min.width, idealWidth: ideal.width, maxWidth: .infinity,
              minHeight: min.height, idealHeight: ideal.height, maxHeight: .infinity)
            .background(SheetResizer(min: min, ideal: ideal))
    }
}

extension View {
    /// The thin row at the top of a flat sheet (Broadcast, Snippets): as high
    /// as a split pane's header, with the app's own icon buttons.
    func sheetBar() -> some View {
        font(.system(size: 11)).padding(.horizontal, 6).frame(height: PaneVeil.D3.headerHeight)
    }
}

/// An icon in a `sheetBar`.
struct SheetBarButton: View {
    let symbol: String
    let name: LocalizedStringKey
    /// Lit: the one action, or a switch that is on.
    var lit = false
    /// What the pointer reads, when the name alone does not say it.
    var help: LocalizedStringKey?
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) { Image(systemName: symbol).font(.system(size: 11)) }
            .buttonStyle(ChromeIconButtonStyle(tint: lit && enabled ? Theme.accent : nil, width: 22, height: 18))
            .opacity(enabled ? 1 : 0.4)
            .accessibilityLabel(name)
            .help(help ?? name)
    }
}

/// The window a view is in: not always the key one.
final class HostWindow {
    fileprivate(set) weak var window: NSWindow?
}

struct HostWindowReader: NSViewRepresentable {
    let host: HostWindow

    func makeNSView(context: Context) -> Probe { Probe(host) }
    func updateNSView(_ view: Probe, context: Context) {}

    final class Probe: NSView {
        private let host: HostWindow
        init(_ host: HostWindow) { self.host = host; super.init(frame: .zero) }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); host.window = window }
    }
}

private struct SheetResizer: NSViewRepresentable {
    let min: CGSize
    let ideal: CGSize

    func makeNSView(context: Context) -> Probe { Probe(min: min, ideal: ideal) }
    func updateNSView(_ view: Probe, context: Context) {}

    final class Probe: NSView {
        private let min: CGSize
        private let ideal: CGSize
        private var done = false

        init(min: CGSize, ideal: CGSize) {
            self.min = min
            self.ideal = ideal
            super.init(frame: .zero)
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            guard let window = newWindow, !done else { return }
            done = true
            window.styleMask.insert(.resizable)
            // Constraints, not `contentMinSize`: SwiftUI sets that back to zero.
            // They start at `ideal`, so the sheet has that size before it is
            // seen; resized afterwards it visibly grew once on opening.
            guard let content = window.contentView else { return }
            let width = content.widthAnchor.constraint(greaterThanOrEqualToConstant: ideal.width)
            let height = content.heightAnchor.constraint(greaterThanOrEqualToConstant: ideal.height)
            NSLayoutConstraint.activate([width, height])
            // After SwiftUI's own first sizing of the sheet, once.
            DispatchQueue.main.async { [min] in
                width.constant = min.width
                height.constant = min.height
            }
        }
    }
}
