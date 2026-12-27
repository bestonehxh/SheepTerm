import AppKit
import SwiftUI

/// Every alert in the app (4.1 (38)): a drop-in for `NSAlert` — same
/// properties, same `addButton` order and response codes
/// (`.alertFirstButtonReturn` …), `runModal()` and
/// `beginSheetModal(for:completionHandler:)` — drawn as the centred glass
/// panel the SSH password and host-key prompts use.
///
/// Why not NSAlert: on macOS 26 it centres its icon and title only while the
/// text block is short (about three rendered lines, no accessory view); past
/// that it flips to the left-aligned layout and nothing public turns that
/// off. The app spent releases keeping every message under that limit and
/// still had dialogs (Quit with a session list, the import diff, the host
/// key fingerprint) hugging the left edge. Here the layout never changes
/// with the length of the text.
///
/// Kept from NSAlert on purpose, because call sites rely on it:
///   • the first button is the default (Return) — reassigning
///     `keyEquivalent` on the returned NSButton works as it did;
///   • a button titled "Cancel" that is not first answers Escape, and
///     Escape (cancelOperation) presses the Cancel button wherever it is;
///   • (4.2 (2)) destructive buttons are red, Cancel sits last and is never
///     drawn blue — see `build`;
///   • `window` is the panel, so `sheetParent?.endSheet(window, …)` tears a
///     sheet down exactly as before;
///   • the object keeps itself alive while a sheet is up, like NSAlert.
@MainActor
final class SheepAlert: NSObject {
    var messageText = ""
    var informativeText = ""
    /// Accepted for call-site compatibility; every alert reads the same.
    var alertStyle: NSAlert.Style = .warning
    var accessoryView: NSView?
    var icon: NSImage?
    /// The 64 pt icon row; off for a wide working dialog like Safe Paste
    /// (the user, 2026-10-09: "ไม่ต้องใส่ icon").
    var showsIcon = true
    /// The informative text on ONE line, as wide as the dialog's column
    /// (Safe Paste's subtitle); cut in the middle if it still overflows.
    var informativeSingleLine = false
    private(set) var buttons: [NSButton] = []

    private var panel: Panel?
    private var sheetCompletion: ((NSApplication.ModalResponse) -> Void)?
    /// Sheets outlive the caller's local `let alert`; NSAlert retains itself
    /// for the duration and so do we.
    private static var presentedSheets: Set<SheepAlert> = []

    static let contentWidth: CGFloat = 288

    /// A button painted the caution yellow (Paste Immediately): neither the
    /// blue default nor a red destructive one — "go, but look first".
    func markCaution(_ button: NSButton) {
        button.identifier = NSUserInterfaceItemIdentifier("sheep.caution")
    }

    private static func isCaution(_ button: NSButton) -> Bool {
        button.identifier?.rawValue == "sheep.caution"
    }

    @discardableResult
    func addButton(withTitle title: String) -> NSButton {
        let button = NSButton(title: title, target: self, action: #selector(buttonPressed(_:)))
        button.bezelStyle = .push
        button.controlSize = .large
        button.tag = NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + buttons.count
        if buttons.isEmpty {
            button.keyEquivalent = "\r"
        } else if Self.isTitle(title, "Cancel") {
            button.keyEquivalent = "\u{1b}"
        } else if Self.isTitle(title, "Don't Save") {
            button.keyEquivalent = "d"
            button.keyEquivalentModifierMask = .command
        }
        buttons.append(button)
        return button
    }

    /// The panel (built on first use) — what `runModal` shows and what a
    /// sheet is attached as.
    var window: NSWindow { build() }

    /// NSAlert compatibility: builds the panel so its size is known.
    func layout() { _ = build() }

    @discardableResult
    func sheepStyled() -> SheepAlert { self }

    /// Discardable like NSAlert's (an Objective-C method never warned):
    /// a one-button "OK" alert has nothing to read back.
    @discardableResult
    func runModal() -> NSApplication.ModalResponse {
        let panel = build()
        Self.center(panel, over: NSApp.keyWindow ?? NSApp.mainWindow)
        let response = NSApp.runModal(for: panel)
        // orderOut, NOT close(): close() would post the last-window-closed
        // question, and a prompt can be the only window on screen (see
        // AuthPrompt.ask).
        panel.orderOut(nil)
        return response
    }

    /// Centred on the window the user is looking at (the user's call,
    /// 2026-10-09: "pop up กลาง window"), not on the screen — on a wide
    /// display `NSWindow.center()` put the alert well away from a window
    /// that sits to one side. No window yet (startup errors) → screen centre.
    static func center(_ panel: NSWindow, over window: NSWindow?) {
        guard let window, window !== panel, window.isVisible else { panel.center(); return }
        let host = window.frame
        let size = panel.frame.size
        var origin = NSPoint(x: host.midX - size.width / 2, y: host.midY - size.height / 2)
        // Keep it on the window's screen.
        if let screen = (window.screen ?? NSScreen.main)?.visibleFrame {
            origin.x = min(max(origin.x, screen.minX), screen.maxX - size.width)
            origin.y = min(max(origin.y, screen.minY), screen.maxY - size.height)
        }
        panel.setFrameOrigin(origin)
    }

    func beginSheetModal(for parent: NSWindow,
                         completionHandler: ((NSApplication.ModalResponse) -> Void)? = nil) {
        let panel = build()
        sheetCompletion = completionHandler
        Self.presentedSheets.insert(self)
        parent.beginSheet(panel) { [self] response in
            panel.orderOut(nil)
            let completion = sheetCompletion
            sheetCompletion = nil
            Self.presentedSheets.remove(self)
            completion?(response)
        }
    }

    @objc private func buttonPressed(_ sender: NSButton) {
        finish(NSApplication.ModalResponse(rawValue: sender.tag))
    }

    /// Escape with no Escape button: press the dismiss button — Cancel, or
    /// the Later / Back / Close / Keep… an alert uses instead (those used to
    /// leave Esc doing nothing).
    fileprivate func cancel() {
        if let cancel = buttons.first(where: Self.isEscape) {
            cancel.performClick(nil)
        }
    }

    private func finish(_ response: NSApplication.ModalResponse) {
        guard let panel else { return }
        if let parent = panel.sheetParent {
            parent.endSheet(panel, returnCode: response)
        } else {
            NSApp.stopModal(withCode: response)
        }
    }

    // MARK: - Building

    fileprivate final class Panel: NSPanel {
        weak var owner: SheepAlert?
        /// The button Return answers when it must not be drawn as the
        /// default (a Cancel — see `build`).
        weak var returnButton: NSButton?
        override var canBecomeKey: Bool { true }
        override func cancelOperation(_ sender: Any?) { owner?.cancel() }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if let returnButton, event.type == .keyDown,
               event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function]).isEmpty,
               event.charactersIgnoringModifiers == "\r" || event.charactersIgnoringModifiers == "\u{3}" {
                returnButton.performClick(nil)
                return true
            }
            return super.performKeyEquivalent(with: event)
        }
    }

    /// Delete…, Remove… and Quit read as destructive wherever they appear;
    /// a call site can mark any other button with `hasDestructiveAction`.
    static func isDestructive(_ button: NSButton) -> Bool {
        button.hasDestructiveAction || isTitle(button.title, "Quit")
            || hasTitlePrefix(button.title, "Delete") || hasTitlePrefix(button.title, "Remove")
    }

    static func isCancel(_ button: NSButton) -> Bool { hasTitlePrefix(button.title, "Cancel") }

    /// The button Esc presses and the row puts next to the action: Cancel,
    /// or the dismiss an alert names otherwise.
    static func isEscape(_ button: NSButton) -> Bool {
        isCancel(button) || escapeTitles.contains { isTitle(button.title, $0) } || button.title.hasPrefix("Keep ")
            || (button.title != translated("Keep") && button.title.hasPrefix(translated("Keep")))
    }
    static let escapeTitles: Set<String> = ["Later", "Back", "Close", "Not Now"]

    /// Call sites pass `String(localized:)` titles, so a button's role is
    /// read from the English word OR its translation — in zh-Hans "取消" is
    /// still Cancel, "删除主机" still destructive.
    private static func translated(_ english: String) -> String {
        String(localized: String.LocalizationValue(english))
    }

    private static func isTitle(_ title: String, _ english: String) -> Bool {
        title == english || title == translated(english)
    }

    private static func hasTitlePrefix(_ title: String, _ english: String) -> Bool {
        title.hasPrefix(english) || title.hasPrefix(translated(english))
    }

    /// The soft blue macOS 26 gives an alert's default button in a dark
    /// window (sampled from the system Quit alert the user liked, 4.2 (2)) —
    /// not the saturated accent, which read too loud on the glass.
    static let defaultBlue = NSColor(srgbRed: 0.42, green: 0.64, blue: 0.82, alpha: 1)
    /// Red and green in the SAME soft tone as `defaultBlue` (the user asked
    /// for one family): destructive buttons, and the host-key Trust button.
    /// Light (6.2 (10)): the same red deepened to C0392B — the soft one
    /// was 3.2:1 as text on a light window.
    static let destructiveRed = Theme.pairNS(light: 0xC0392B, dark: 0xD67373)
    static let confirmGreen = NSColor(srgbRed: 0.42, green: 0.72, blue: 0.52, alpha: 1)
    /// The same family's yellow: "Connect Once" on the host-key card — a
    /// caution, between Cancel and the green Trust (the user, 2026-10-09).
    static let cautionYellow = NSColor(srgbRed: 0.86, green: 0.72, blue: 0.40, alpha: 1)

    /// A filled capsule in `color` with white text, the height of a large
    /// push button.
    private static func paint(_ button: NSButton, _ color: NSColor) {
        button.isBordered = false
        button.wantsLayer = true
        button.layer?.backgroundColor = color.cgColor
        button.layer?.cornerRadius = 14
        button.attributedTitle = NSAttributedString(string: button.title, attributes: [
            .foregroundColor: NSColor.white,
            .font: NSFont.systemFont(ofSize: NSFont.systemFontSize(for: .large), weight: .semibold),
        ])
        button.heightAnchor.constraint(equalToConstant: 28).isActive = true
    }

    private func build() -> Panel {
        if let panel { return panel }
        if buttons.isEmpty { addButton(withTitle: String(localized: "OK")) }
        // The column is the popup's 288 — or as wide as an accessory that
        // asks for more (Safe Paste's command preview: configs run long to
        // the right, so the dialog is landscape and one fixed size).
        let width = max(Self.contentWidth, accessoryView?.frame.width ?? 0)

        let panel = Panel(
            contentRect: NSRect(x: 0, y: 0, width: width + 56, height: 200),
            styleMask: [.titled, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.owner = self
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            panel.standardWindowButton(type)?.isHidden = true
        }

        var rows: [NSView] = []

        let iconView = NSImageView(image: icon ?? NSApp.applicationIconImage)
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 64),
            iconView.heightAnchor.constraint(equalToConstant: 64),
        ])
        if showsIcon { rows.append(iconView) }

        let text = NSStackView()
        text.orientation = .vertical
        text.alignment = .centerX
        text.spacing = 6
        if !messageText.isEmpty {
            text.addArrangedSubview(Self.label(messageText,
                                               font: .systemFont(ofSize: 14, weight: .semibold),
                                               color: .labelColor))
        }
        if !informativeText.isEmpty, informativeSingleLine {
            let line = NSTextField(labelWithString: informativeText)
            line.font = .systemFont(ofSize: 12)
            line.textColor = .secondaryLabelColor
            line.alignment = .center
            line.lineBreakMode = .byTruncatingMiddle
            line.maximumNumberOfLines = 1
            line.translatesAutoresizingMaskIntoConstraints = false
            line.widthAnchor.constraint(lessThanOrEqualToConstant: width).isActive = true
            line.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            text.addArrangedSubview(line)
        } else if !informativeText.isEmpty {
            text.addArrangedSubview(Self.label(informativeText,
                                               font: .systemFont(ofSize: 12),
                                               color: .secondaryLabelColor))
        }
        rows.append(text)

        if let accessoryView {
            // An accessory arrives with its own frame (as NSAlert expects);
            // keep that size, never wider than the text column.
            let size = accessoryView.frame.size
            accessoryView.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                accessoryView.widthAnchor.constraint(equalToConstant: min(max(size.width, 1), width)),
                accessoryView.heightAnchor.constraint(equalToConstant: max(size.height, 1)),
            ])
            rows.append(accessoryView)
        }

        // Two buttons side by side (as NSAlert lays out a short pair), three
        // or more stacked; every button the full width it is given.
        // A button marked `hasDestructiveAction` (Quit, Delete) is painted
        // red, the way the system marks one; Return/Escape are untouched —
        // the call site still decides which button is the default.
        // One look across the app (4.2 (2), the user's rules):
        //  • destructive buttons are red — drawn by hand, because
        //    `bezelColor` only shows while the window is key;
        //  • Cancel is never painted as the default: where Cancel answers
        //    Return, the panel maps Return to it instead of the button's
        //    key equivalent (which is what turns a button blue);
        //  • the order on screen is Apple's — see the layout below.
        for button in buttons where Self.isCancel(button) && button.keyEquivalent == "\r" {
            button.keyEquivalent = ""
            panel.returnButton = button
        }
        // The default (Return) button that is NOT a Cancel — OK, Import,
        // Replace… — stays the familiar blue, drawn by hand for the same
        // reason as the red one: `bezelColor`/default tint only show while
        // the window is key.
        for button in buttons where button.keyEquivalent == "\r" && !Self.isDestructive(button) {
            Self.paint(button, Self.defaultBlue)
            // A borderless button is not the window's default button, so the
            // panel answers Return for it (as it does for a Cancel default).
            panel.returnButton = button
        }
        // When Cancel holds Return (Paste, Open Known Hosts…), the first
        // other non-destructive button is still the dialog's main action:
        // blue like any default, but it does NOT answer Return.
        if panel.returnButton.map(Self.isCancel) == true,
           let primary = buttons.first(where: { !Self.isCancel($0) && !Self.isDestructive($0) }) {
            Self.paint(primary, Self.defaultBlue)
        }
        for button in buttons where Self.isDestructive(button) {
            Self.paint(button, Self.destructiveRed)
        }
        for button in buttons where Self.isCaution(button) {
            Self.paint(button, Self.cautionYellow)
        }
        // A wide dialog (an accessory asked for more than the 288 column —
        // Safe Paste) puts its buttons in ONE row of fixed-width capsules,
        // Cancel on the left and the main action on the right, the way a
        // macOS sheet does; stretching them to 620 pt read as bars (the
        // user, 2026-10-09).
        let wide = width > Self.contentWidth
        // Apple's order (macOS HIG, the user's call 2026-10-10 — replacing
        // the 4.2 (2) "Cancel last" rule): in a ROW the action is rightmost,
        // the dismiss (Cancel / Later / Back / Close / Keep…) immediately to
        // its left, and any further alternative at the far left behind a
        // gap. In a STACK (macOS 26 alerts) the first action is on top and
        // the dismiss at the bottom. Only the order on screen changes:
        // response codes still follow addButton order, and Return still goes
        // to whichever button the call site made the default.
        let dismiss = buttons.filter(Self.isEscape)
        let actions = buttons.filter { !Self.isEscape($0) }
        // The button the row ends with: the first action added (the one a
        // Cancel-first destructive alert adds second is still its action).
        let main = actions.first
        let alternatives = Array(actions.dropFirst())
        let half = (width - 10) / 2
        let pairFits = !wide && buttons.count == 2
            && buttons.allSatisfy { $0.attributedTitle.size().width + 32 <= half }
        if wide || pairFits {
            var row: [NSView] = []
            if wide {
                row += alternatives.reversed() as [NSView]
                let gap = NSView()
                gap.setContentHuggingPriority(.defaultLow, for: .horizontal)
                row.append(gap)
                row += dismiss as [NSView]
                if let main { row.append(main) }
            } else {
                // A pair: [dismiss][action], or [second][first] with no dismiss.
                row = dismiss.isEmpty ? Array(buttons.reversed()) : dismiss + actions
            }
            let buttonStack = NSStackView(views: row)
            buttonStack.orientation = .horizontal
            buttonStack.spacing = 10
            buttonStack.translatesAutoresizingMaskIntoConstraints = false
            if wide {
                for button in buttons {
                    button.widthAnchor.constraint(equalToConstant: 176).isActive = true
                }
                buttonStack.distribution = .fill      // the gap takes the slack
                buttonStack.widthAnchor.constraint(equalToConstant: width).isActive = true
            } else {
                buttonStack.distribution = .fillEqually
                buttonStack.widthAnchor.constraint(equalToConstant: width).isActive = true
            }
            rows.append(buttonStack)
        } else {
            let buttonStack = NSStackView(views: actions + dismiss)
            buttonStack.orientation = .vertical
            buttonStack.distribution = .fillEqually
            buttonStack.spacing = 8
            buttonStack.translatesAutoresizingMaskIntoConstraints = false
            buttonStack.widthAnchor.constraint(equalToConstant: width).isActive = true
            for button in buttons {
                button.widthAnchor.constraint(equalToConstant: width).isActive = true
            }
            rows.append(buttonStack)
        }

        let column = NSStackView(views: rows)
        column.orientation = .vertical
        column.alignment = .centerX
        column.spacing = 16
        if showsIcon { column.setCustomSpacing(14, after: iconView) }
        // No icon: the title is the first row, 16 pt from the top (28 left an
        // empty band above an icon-less sheet's title, 6.0 (12)).
        column.edgeInsets = NSEdgeInsets(top: showsIcon ? 28 : 16, left: 28, bottom: 24, right: 28)
        column.translatesAutoresizingMaskIntoConstraints = false

        // The glass chrome, drawn by the same SwiftUI shape the password
        // prompt uses, behind the AppKit content.
        let chrome = NSHostingView(rootView: SheepAlertChrome())
        chrome.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView()
        container.addSubview(chrome)
        container.addSubview(column)
        NSLayoutConstraint.activate([
            chrome.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            chrome.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            chrome.topAnchor.constraint(equalTo: container.topAnchor),
            chrome.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            column.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            column.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            column.topAnchor.constraint(equalTo: container.topAnchor),
            column.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            column.widthAnchor.constraint(equalToConstant: width + 56),
        ])
        panel.contentView = container
        container.layoutSubtreeIfNeeded()
        panel.setContentSize(NSSize(width: width + 56, height: column.fittingSize.height))
        self.panel = panel
        return panel
    }

    private static func label(_ string: String, font: NSFont, color: NSColor) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: string)
        label.font = font
        label.textColor = color
        label.alignment = .center
        label.isSelectable = false
        label.preferredMaxLayoutWidth = contentWidth
        label.translatesAutoresizingMaskIntoConstraints = false
        label.widthAnchor.constraint(lessThanOrEqualToConstant: contentWidth).isActive = true
        label.setContentCompressionResistancePriority(.required, for: .vertical)
        return label
    }
}

/// The rounded glass of `AuthPromptView`, as a background.
private struct SheepAlertChrome: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 24)
            .fill(.ultraThinMaterial)
            .overlay(
                RoundedRectangle(cornerRadius: 24)
                    .stroke(
                        LinearGradient(
                            colors: [Color.white.opacity(0.25), Color.white.opacity(0.06)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 1
                    )
            )
            // The panel is titled (for key status) with a hidden, full-size
            // titlebar: without this the glass respected the 32 pt titlebar
            // safe area and slid down under the content.
            .ignoresSafeArea()
    }
}

extension NSWindow {
    /// Runs `show` once this window has no sheet, unless `isWanted` says no by
    /// then. All tabs share one window, and a sheet AppKit queues behind
    /// another cannot be told from it (6.2 (16)): ending "the attached one"
    /// closed the user's half-filled Add Host, or answered another tab's
    /// question.
    func whenNoSheet(isWanted: @escaping @MainActor () -> Bool, show: @escaping @MainActor () -> Void) {
        guard isWanted() else { return }
        guard attachedSheet != nil else { show(); return }
        final class Watch { var token: NSObjectProtocol? }
        let watch = Watch()
        watch.token = NotificationCenter.default.addObserver(forName: NSWindow.didEndSheetNotification, object: self, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                if let token = watch.token { NotificationCenter.default.removeObserver(token) }
                watch.token = nil
                // The next turn: the sheet is still attached while this posts.
                DispatchQueue.main.async { self?.whenNoSheet(isWanted: isWanted, show: show) }
            }
        }
    }
}
