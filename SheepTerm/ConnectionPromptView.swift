import AppKit
import Combine
import SwiftUI
import Synchronization

/// What a connection prompt asks (4.2 (9)). Built on the worker queue from
/// the worker's own question, shown on the main actor by
/// `SessionTerminalHost.presentPrompt`. Everything in it already went
/// through `SSHWorker.printable` — the host is the user's, but a challenge's
/// text and a key type are the server's.
nonisolated struct ConnectionPrompt: Sendable {
    enum Step: Sendable {
        case username
        /// `account` = "user@host".
        case password(account: String)
        /// A keyboard-interactive question in the server's words; `secure`
        /// mirrors the server's echo flag.
        case challenge(text: String, secure: Bool)
        case hostKey(SSHWorker.HostKeyQuestion)
    }
    let step: Step
    /// Who asks: the tab's host, or the jump host when `viaJump`.
    let host: String
    /// The question is the bastion's login, not the tab's host's.
    let viaJump: Bool
    /// The tab's own host (for the jump-host tooltip).
    let tabHost: String
    /// The worker's prompt text, for the main-thread fallback panel.
    let fallbackText: String
    /// The server refused the last answer on this same connection and lets
    /// the user try again: the same page, field empty, a red line under it.
    var rejected = false
    /// Its own words for that, when it gave any.
    var why: String?

    var isSecure: Bool {
        switch step {
        case .password: return true
        case .challenge(_, let secure): return secure
        case .username, .hostKey: return false
        }
    }
}

/// How a question card was answered. `.cancel` covers Escape, Close and a
/// card taken down unanswered (tab closed, a newer question).
enum ConnectionPromptReply {
    case text(String)
    /// Host key: "Add and continue" (saved to known_hosts).
    case trust
    /// Host key: "Continue" (this session only, nothing saved).
    case trustOnce
    case cancel
}

extension ConnectionPrompt {
    /// Which node of the stage track the question belongs to.
    var stage: ConnectionStage {
        switch step {
        case .hostKey: return .hostKey
        case .username: return .user
        case .password, .challenge: return .password
        }
    }

    /// The text question as `ConnectionCardPlan` sees it (nil: host key).
    var planQuestion: ConnectionCardPlan.Question? {
        switch step {
        case .username: return .username
        case .password: return .password
        case .challenge(_, let secure): return .challenge(secure: secure)
        case .hostKey: return nil
        }
    }

    /// The text question's page (stage, red line, buttons).
    var plan: ConnectionCardPlan.Page? {
        planQuestion.map { ConnectionCardPlan.question($0, rejected: rejected, why: why) }
    }
}

/// The card's header: the session's title and "SSH address:port".
struct ConnectionCardHeader {
    let title: String
    let subtitle: String
}

/// A web tab's untrusted certificate (`WebTabController`): the same question
/// as an SSH host key, on the same card.
struct WebCertificateQuestion {
    /// The server the certificate is for ("10.0.0.1:8443").
    let server: String
    /// Lowercase hex SHA-256 of the leaf (`WebTrust.hex`).
    let fingerprint: String
    /// A different certificate was trusted for this host before.
    let changed: Bool
    /// "Trust & Connect" is offered only for the saved host's own server —
    /// a third-party server on the page can be let in once, never pinned.
    let canTrust: Bool
    /// It showed a key when it was trusted and shows none now: there is nothing to compare.
    var noKey = false
}

/// What the card shows below the stage track.
enum ConnectionCardPage {
    /// "Connecting…" / "Authenticating…" with a spinner; Close cancels the
    /// connection.
    case progress(String)
    /// One of the worker's questions.
    case question(ConnectionPrompt)
    /// The connection failed: the reason in red, Close (and, for a pinned
    /// key that no longer matches, Open Known Hosts…; for anything Try
    /// Again can help, Try Again — the default). Buttons per `plan`.
    case failure(title: String, message: String, hostKeyProblem: Bool, plan: ConnectionCardPlan.Page)
    /// A web tab's certificate question (answers .trust / .trustOnce / .cancel).
    case certificate(WebCertificateQuestion)
    /// A tab brought back at launch (Reopen Last Tabs, 6.1 (35)): nothing is
    /// dialled until Connect (it answers `.tryAgain`; Return too).
    case waiting
}

/// What the user did on the card.
enum ConnectionCardAction {
    case answer(ConnectionPromptReply)
    /// Close on a progress or failure page (Escape too).
    case close
    case openKnownHosts
    /// Failure page: connect to the same host again, from the start.
    case tryAgain
}

/// What the card shows, observed by `ConnectionCardContent`.
@MainActor
final class ConnectionCardModel: ObservableObject {
    @Published var header: ConnectionCardHeader
    @Published var stage: ConnectionStage = .connect
    @Published var page: ConnectionCardPage = .progress(String(localized: "Connecting…"))
    /// Bumped by every `show`: the page's own state (what was typed) is
    /// discarded with the page.
    @Published var pageID = 0
    /// Bumped to put the caret in the page's field (`PopupTextEntry`).
    @Published var focusRequest = 0
    /// The page being shown replaced one that had the keyboard: its field
    /// takes the caret on appear.
    @Published var focusOnAppear = false
    /// Over the window instead of in its pane (`ConnectionCardView.sit`).
    @Published var floats = false
    /// What is in the page's field. Here, not in the page: SwiftUI drops a field's text when the card changes places.
    @Published var typed = ""
    /// Every stage the same size (the user's rule): the tallest page's
    /// height, measured once. nil while measuring.
    var fixedHeight: CGFloat?

    var onAction: ((ConnectionCardAction) -> Void)?
    /// The question page's state: busy from the moment an answer is
    /// submitted until the next page replaces it (`show` makes a new one).
    @Published var entry = ConnectionCardPlan.Entry(question: nil)
    /// Cancel while `entry.busy`: the answer is with the worker already, so
    /// this cancels the connection (set by `show` for question pages).
    var onBusyCancel: (() -> Void)?
    var onFocus: (() -> Void)?
    var onTap: (() -> Void)?
    /// The keyboard is still where it was when the card asked for it.
    var mayFocus: (() -> Bool)?

    init(header: ConnectionCardHeader) {
        self.header = header
    }

    /// At most once per page — but the page stays after Open Known Hosts…, and its other buttons with it.
    func send(_ action: ConnectionCardAction) {
        guard let onAction else { return }
        // Pages change in place: the second click of a double click must not trust a key nobody has seen yet.
        switch action {
        case .answer(.trust), .answer(.trustOnce):
            if ProcessInfo.processInfo.systemUptime - shownAt < Self.unseen { return NSSound.beep() }
        default: break
        }
        if case .openKnownHosts = action { return onAction(action) }
        self.onAction = nil
        onAction(action)
    }

    /// When the page came up.
    var shownAt = 0.0
    static let unseen = 0.5

    /// Return in the field, or its button. `ConnectionCardPlan.Entry` decides: empty is not an answer the worker can use
    /// (Escape cancels; Return on empty says no), and a second submit while waiting for the server answers nothing.
    func submit() {
        switch entry.submit(typed) {
        case .send(let value):
            typed = ""
            half = nil
            keepsKeys = true
            if case .question(let prompt) = page, case .username = prompt.step { ahead = .init(); aheadRest = .init(at: ProcessInfo.processInfo.systemUptime, isReturn: true); aheadFor = (prompt.host, prompt.viaJump) }
            send(.answer(.text(value)))
            // The field is off now: the keyboard moves to the card, so Escape still reaches it.
            DispatchQueue.main.async { [weak self] in self?.onTap?() }
        case .refuseEmpty: NSSound.beep()
        case .ignored: break
        }
    }

    /// An answer is out, or the next page's field is not there yet: the keyboard is with the window for a moment, and still
    /// this card's. Until it is somewhere else, or something else is pressed.
    var keepsKeys = false
    /// Typed before the password question came (nil: nothing is kept).
    var ahead: ConnectionCardPlan.Ahead?
    /// From its last key, or from the answer to the user name: by habit the password is typed right behind it.
    var aheadRest: ConnectionCardPlan.Rest?
    /// From the last key typed into this page's field and not sent yet: should the page go in the middle of it.
    var half: ConnectionCardPlan.Rest?
    /// Whose question it is for: every hop of a route is `viaJump`.
    private var aheadFor = (host: "", viaJump: false)

    /// The next page takes what was typed ahead, or it is gone; "Authenticating…" in between keeps it.
    func takeAhead(for page: ConnectionCardPage) -> ConnectionCardPlan.Ahead? {
        if case .progress = page { return nil }
        defer { ahead = nil }
        guard case .question(let prompt) = page, (prompt.host, prompt.viaJump) == aheadFor, ConnectionCardPlan.Ahead.fits(prompt.planQuestion, rejected: prompt.rejected) else { return nil }
        return ahead
    }

    /// Tab never leaves the card: the next key view is the terminal beside it. "name, Tab, password, Return" is how a login
    /// is typed, so after a user name it goes on to the password.
    func tab() {
        if case .question(let prompt) = page, case .username = prompt.step, !typed.isEmpty { submit() }
    }

    /// The stage track: SSH's five nodes, or a web tab's three (`webTrack`).
    @Published var webTrack = false
    /// A Files tab's track (`FilesPlan.cardNodes`): the SSH nodes with
    /// "Files" last, fewer for FTP / TFTP. nil = not a Files tab.
    @Published var filesTrack: [FilesPlan.CardNode]?
    /// A Remote Desktop tab's track (`DesktopPlan.track`). nil = not one.
    @Published var desktopTrack: [DesktopPlan.Node]?
    /// Remote Desktop: the password page's Save box. Off at first, and kept over a wrong password.
    @Published var savesLogin = false

    func escape() {
        switch page {
        case .question:
            switch entry.cancel() {
            case .cancelQuestion: send(.answer(.cancel))
            case .cancelConnection: onBusyCancel?()
            }
        case .certificate: send(.answer(.cancel))
        // The card is the pane until it connects; the tab goes by its own ×.
        case .waiting: NSSound.beep()
        default: send(.close)
        }
    }

    var hasField: Bool {
        if entry.busy { return false }
        if case .question(let prompt) = page, case .hostKey = prompt.step { return false }
        if case .question = page { return true }
        return false
    }
}

/// The card a session shows while it connects (4.2 (9)) — the EXISTING
/// popups put in the tab (the user's word: "เอาของ popup เดิมมาเลย"): the
/// same glass (`popupChrome`), width, title/text layout, text entry
/// (`PopupTextEntry`), fingerprint block (`FingerprintBlock`) and buttons as
/// AuthPromptView / HostKeyPromptView. Since 6.0 (10) no icon: the stage
/// track (one segmented capsule) is the top of the card. Every stage has
/// the same frame AND the same four slots at the same heights — track,
/// two title lines, the band (field + its red line), buttons — so nothing
/// moves between steps (the user's layout, 2026-10-27).
///
/// This AppKit view hosts the SwiftUI content and is the responder chain's
/// stop: it handles Return/Escape on pages without a field and swallows every
/// other key, so nothing typed here can reach the terminal view behind it
/// (its next responder) and the device. `SessionTerminalHost` places it —
/// centred over the dimmed terminal, or over the window when the pane is too
/// small (`sit`). See ARCHITECTURE.md §15.
final class ConnectionCardView: NSView {
    let model: ConnectionCardModel
    private let hosting: NSHostingView<ConnectionCardContent>

    /// The card's one size, every stage: measured from the host-key page
    /// (the tallest) once.
    static let cardSize: NSSize = {
        let sample = ConnectionCardModel(header: ConnectionCardHeader(title: "sample", subtitle: "SSH 255.255.255.255:65535"))
        let question = SSHWorker.HostKeyQuestion(host: "255.255.255.255", port: 65535, keyType: "ecdsa-sha2-nistp521",
                                                 fingerprint: "SHA256:" + String(repeating: "W", count: 43))
        sample.stage = .hostKey
        sample.page = .question(ConnectionPrompt(step: .hostKey(question), host: "255.255.255.255", viaJump: true,
                                                 tabHost: "255.255.255.255", fallbackText: ""))
        let probe = NSHostingView(rootView: ConnectionCardContent(model: sample))
        let size = probe.fittingSize
        return NSSize(width: ceil(size.width), height: ceil(size.height))
    }()

    /// The card's width, every stage (content column 424 + 2 × 28): an
    /// SSH fingerprint fits on one line with its key type beside it.
    static let cardWidth: CGFloat = 480

    var header: ConnectionCardHeader { model.header }
    var stage: ConnectionStage { model.stage }
    var page: ConnectionCardPage { model.page }

    var onFocus: (() -> Void)?

    init(header: ConnectionCardHeader) {
        model = ConnectionCardModel(header: header)
        model.fixedHeight = Self.cardSize.height
        hosting = NSHostingView(rootView: ConnectionCardContent(model: model))
        super.init(frame: NSRect(origin: .zero, size: Self.cardSize))
        autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin, .maxYMargin]
        hosting.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: trailingAnchor),
            hosting.topAnchor.constraint(equalTo: topAnchor),
            hosting.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        model.onTap = { [weak self] in self?.takeKeyboard() }
        model.mayFocus = { [weak self] in self?.mayFocus() ?? false }
        model.onFocus = { [weak self] in self?.raise(); self?.onFocus?() }
        NotificationCenter.default.addObserver(self, selector: #selector(themeChanged), name: Theme.terminalThemeDidChange, object: nil)
    }

    @objc private func themeChanged() { wearTheme(); model.objectWillChange.send() }

    /// The ground is the terminal theme's, so its text is too: in a pane from the pane (`PaneLeafView.updateCard`), over the
    /// window from here.
    private func wearTheme() {
        appearance = model.floats ? NSAppearance(named: Theme.currentTerminalTheme.isLight ? .aqua : .darkAqua) : nil
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Shows `page` at `stage`; `action` replaces the previous page's
    /// handler. The keyboard stays with the card across pages.
    func show(stage: ConnectionStage, page: ConnectionCardPage, busyCancel: (() -> Void)? = nil,
              action: @escaping (ConnectionCardAction) -> Void) {
        let hadKeyboard = isMine
        model.keepsKeys = hadKeyboard
        let before = model.ahead, ahead = model.takeAhead(for: page)
        if ahead != nil { rest = nil } else if before != nil, model.ahead == nil { rest = model.aheadRest }
        model.shownAt = ProcessInfo.processInfo.systemUptime
        if model.ahead == nil, ahead == nil { dead = 0 }
        if case .question(let prompt) = page {
            model.entry = ConnectionCardPlan.Entry(question: prompt.planQuestion)
        } else {
            model.entry = ConnectionCardPlan.Entry(question: nil)
        }
        model.onBusyCancel = busyCancel
        model.focusOnAppear = hadKeyboard
        model.stage = stage
        model.page = page
        // Its first letters were refused, before there was a field: a password without them must not go out.
        // Nor must its Return say No to a key question that came up in the middle of it.
        if case .progress = page {} else {
            // The latest: this card may still have one of a connection long gone.
            // A password typed ahead with its Return begins nothing itself; what was typed behind that Return does.
            if ahead?.submits != false { rest = .latest(rest, refused, model.half) }
            refused = nil
            model.half = nil
        }
        model.typed = ahead?.text ?? ""
        keepsAhead = !model.typed.isEmpty
        userSelects = false
        selectsTyped = ahead?.selected == true && ahead?.submits == false
        model.pageID &+= 1
        Self.pages += 1; number = Self.pages
        model.onAction = action
        if ahead?.submits == true {
            submits = true
            DispatchQueue.main.async { [weak self, id = model.pageID] in
                guard let self else { return }
                submits = false
                if model.pageID == id { model.submit() }
            }
        }
        if hadKeyboard {
            asked = window?.firstResponder
            // After SwiftUI has installed the new page.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if mayFocus() { takeKeyboard() } else { model.focusOnAppear = false }
            }
        }
    }

    // MARK: - place

    /// A page shown while the card had the keyboard focuses its field as it appears — once. SwiftUI says "appear" again each
    /// time the tab or the pane comes back, when the keyboard may be somewhere else.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { model.focusOnAppear = false; endDrag() }
        else { model.shownAt = ProcessInfo.processInfo.systemUptime }     // made behind another tab, it is seen only now
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        for name in [NSMenu.willSendActionNotification, NSMenu.didSendActionNotification] { NotificationCenter.default.removeObserver(self, name: name, object: nil) }
        guard newWindow != nil else { return }
        NotificationCenter.default.addObserver(self, selector: #selector(menuActs), name: NSMenu.willSendActionNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(menuActed), name: NSMenu.didSendActionNotification, object: nil)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .keyDown]) { [weak self] event in
            guard let self, let window, event.window === window else { return event }
            return event.type == .keyDown ? key(event) : press(event)
        }
    }

    /// Every page of every card has its own number, and `last` is the last press on any of them.
    private static var pages = 0
    private var number = 0
    private static var last: (time: Double, at: NSPoint, page: Int)?
    /// The second press of a double click counts only on the page the first was made on. It was for the button that was there:
    /// Connect had become Cancel, a failed tab's Close the Connect Once of the next host, or of a neighbour whose card moved here.
    private func isLate(_ event: NSEvent) -> Bool {
        let at = event.locationInWindow
        // Not longer than a second, whatever the user's double-click speed: two buttons of two pages are often in one place.
        let within = min(max(ConnectionCardModel.unseen, NSEvent.doubleClickInterval), 1)
        let first = Self.last.flatMap { event.timestamp - $0.time < within && hypot(at.x - $0.at.x, at.y - $0.at.y) < 10 ? $0.page : nil }
        // A third press is as late as the second.
        Self.last = (event.timestamp, at, first ?? number)
        return first ?? number != number
    }

    /// Paste chosen in a menu: no key press, but what ⌘V does here goes for it too. ⌘V itself goes through the menu as well.
    private func menuPastes(_ note: Notification) -> Bool {
        guard !pastesByKey, let action = (note.userInfo?["MenuItem"] as? NSMenuItem)?.action else { return false }
        return [#selector(NSText.paste(_:)), #selector(NSTextView.pasteAsPlainText(_:))].contains(action)
    }
    private var pastesByKey = false

    @objc private func menuActs(_ note: Notification) {
        if menuPastes(note), hasKeyboard, let text = window?.firstResponder as? NSTextView, text.isEditable { caretBehind(text) }
    }

    @objc private func menuActed(_ note: Notification) {
        if menuPastes(note), isMine || isNext {
            // Chosen for this page: the end of a rest, as a press is. Without a field it went nowhere, and begins one.
            if model.hasField { rest = nil; model.half = .init(at: ProcessInfo.processInfo.systemUptime, isReturn: false) } else {
                refused = .init(at: ProcessInfo.processInfo.systemUptime, isReturn: false)
                if model.ahead != nil { model.aheadRest = refused }
            }
        }
        if (note.userInfo?["MenuItem"] as? NSMenuItem)?.action == #selector(NSText.selectAll(_:)), hasKeyboard { userSelects = true }
    }

    /// SwiftUI's buttons and selectable texts say nothing to this view, so it looks at the events themselves.
    private var monitor: Any?

    /// A press anywhere on the card, a button too, gives it the keyboard and chooses its pane: what is typed after
    /// "Trust & Connect" is the password, and it must not go to the terminal that had the keyboard before.
    private func press(_ event: NSEvent) -> NSEvent? {
        dead = 0
        rest = nil
        refused = nil
        model.aheadRest = nil
        model.half = nil
        guard let hit = hit(by: event) else { model.keepsKeys = false; return event }
        if isLate(event) { NSSound.beep(); return nil }
        keepsAhead = false
        selectsTyped = false
        userSelects = sequence(first: hit, next: \.superview).contains { ($0 as? NSTextField)?.isEditable == true }
        // In the field the press itself does both, and puts the caret where it was made.
        if !hasKeyboard, (hit as? NSTextField)?.isEditable != true { takeKeyboard() }
        if model.floats, isGround(convert(event.locationInWindow, from: nil)) { drag(from: event) }
        return event
    }

    private func key(_ event: NSEvent) -> NSEvent? {
        if !hasKeyboard, window?.firstResponder !== window { model.keepsKeys = false }
        guard isMine || isNext else { dead = 0; rest = nil; refused = nil; return event }
        Self.last = nil                      // typed in between: no double click any more
        // Held a moment too long, they would answer the next page too, and the next tab's.
        if event.isARepeat, event.keyCode == 53 || Self.isReturn(event) { return nil }
        let held = event.modifierFlags.intersection([.command, .control, .option, .shift])
        // Typed ahead with its Return, and about to be sent: nothing more goes into it.
        if submits, event.keyCode != 53, held.isDisjoint(with: [.command, .control]) { refuse(event); NSSound.beep(); return nil }
        if let begun = Self.elsewhere(before: event) { rest = .latest(rest, begun) }
        if rest != nil {
            // A paste is typing as well; into a field that hides it, it is the whole password at last.
            let pastes = Self.pastes(event)
            var hides = false; if case .question(let prompt) = model.page { hides = ConnectionCardPlan.Ahead.fits(prompt.planQuestion, rejected: false) }
            // Meant for what was there before; nobody has read this page yet, and it would close the tab.
            if event.keyCode == 53, case .failure = model.page, rest?.runs(at: event.timestamp) == true { rest = nil; NSSound.beep(); return nil }
            if event.keyCode == 53 || pastes && hides || rest?.takes(at: event.timestamp, isReturn: Self.isReturn(event)) != true { rest = nil }
            else if pastes || held.isDisjoint(with: [.command, .control]) { NSSound.beep(); return nil }       // ⌘A, ⌃W and the like go on
        }
        if model.hasField { model.half = Self.isReturn(event) ? nil : Self.typed(model.half, event) }
        // Shift with an arrow, Home, End, Page Up or Down; ⌃⇧A and its like; ⌘A.
        let selects = held.contains(.shift) && ((115...126).contains(event.keyCode) && event.keyCode != 117 || held.contains(.control))
            || held == .command && Self.isKey(event, "a")
        // Selecting and clearing what no field shows yet.
        let waits = model.ahead != nil && !model.hasField
        if waits { model.aheadRest = .init(at: event.timestamp, isReturn: Self.isReturn(event)) }
        if waits || awaitsCaret {
            if held == .command, Self.isKey(event, "a") {
                if waits { model.ahead?.select() } else { selectsTyped = true }
                return nil
            }
            if Self.clears(event) {
                dead = 0
                if waits { model.ahead?.clear() } else { model.typed = ""; selectsTyped = false }
                return nil
            }
        }
        if !model.hasField, !waits || model.ahead?.submits == true { refuse(event) }
        guard held.isDisjoint(with: [.command, .control]) else {
            if hasKeyboard, selects { userSelects = true }
            return held == .command && Self.isKey(event, "v") ? paste(event) : event
        }
        if waits { return type(ahead: event) }
        let text = window?.firstResponder as? NSTextView
        if awaitsCaret { return type(before: event) }
        if let text, text.isEditable {
            keepsAhead = false
            if selects { userSelects = true } else { caretBehind(text) }
            // An accent typed before the caret came: its letter goes in with it.
            if dead != 0, event.keyCode != 53 {
                let s = characters(event)
                if !s.isEmpty { text.insertText(s, replacementRange: NSRange(location: NSNotFound, length: 0)) }
                if !Self.isEnd(event) { return nil }
            }
        }
        if event.modifierFlags.contains(.option) { return event }
        if text?.hasMarkedText() == true { return event }                // the input method's own
        switch event.keyCode {
        case 48: model.tab(); return nil
        // A fingerprint or a message being selected has the keyboard: Return still answers the page.
        case 36, 76: if let text, !text.isEditable { keyDown(with: event); return nil }
        default: break
        }
        return event
    }

    /// The page has its field, and the caret is not in it, or its text not yet: that is still on its way there, and a key put
    /// in now would be written over by it, or it by the key.
    private var awaitsCaret: Bool {
        guard model.hasField else { return false }
        guard let text = window?.firstResponder as? NSTextView else { return true }
        return keepsAhead && text.isEditable && (text.string as NSString).length != (model.typed as NSString).length
    }

    /// A field that gets the caret selects all it holds, a moment late sometimes: what comes now goes after the text, not over
    /// it. What the user selected is theirs to replace.
    private func caretBehind(_ text: NSTextView) {
        let n = (text.string as NSString).length
        if selectsTyped { selectsTyped = false; userSelects = false; return text.setSelectedRange(NSRange(location: 0, length: n)) }
        if userSelects { userSelects = false }
        else if n > 0, text.selectedRange() == NSRange(location: 0, length: n) { text.setSelectedRange(NSRange(location: n, length: 0)) }
    }

    /// A layout with other letters may say the Latin one in only one of the two.
    private static func isKey(_ event: NSEvent, _ letter: String) -> Bool { event.characters?.lowercased() == letter || event.charactersIgnoringModifiers?.lowercased() == letter }

    /// ⌘V as it is typed after a user name, by who has the password from a password manager: kept like typed letters.
    private func paste(_ event: NSEvent) -> NSEvent? {
        dead = 0
        let waits = model.ahead != nil && !model.hasField
        guard waits || awaitsCaret else {
            if let text = window?.firstResponder as? NSTextView, text.isEditable { caretBehind(text) }
            pastesByKey = true
            DispatchQueue.main.async { [weak self] in self?.pastesByKey = false }
            return event
        }
        let s = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .newlines) ?? ""
        if waits { if model.ahead?.type(s) != true { NSSound.beep() } } else { put(before: s) }
        return nil
    }

    /// An accent waiting for its letter (a dead key), in a key press the input system does not see.
    private var dead: UInt32 = 0

    /// The password typed ahead is sent in the next turn of the loop.
    private var submits = false

    // Typing that no card took: the last letters of a word can still go into the field a tab was opened from (the search, a
    // sheet that is closing), and the caret comes into the card in the middle of it. When, never what.
    private static var keys: (last: (at: Double, rest: ConnectionCardPlan.Rest?), before: (at: Double, rest: ConnectionCardPlan.Rest?)) = ((0, nil), (0, nil))
    private static var takenAt = 0.0
    private static var watch: Any?

    static func watchTyping() {
        guard watch == nil else { return }
        watch = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .keyDown]) { event in
            // Return ends what was typed there: it is what opened the tab. So does a command, as a press.
            let ends = event.type == .leftMouseDown || isReturn(event) || event.modifierFlags.contains(.command) && !pastes(event)
            keys = ((event.timestamp, ends ? nil : typed(keys.last.rest, event)), keys.last)
            return event
        }
    }

    /// A command the app's own monitor kept (⌘W ⌘T ⇧⌘H): macOS calls the monitors in no fixed order, `watch` may not have seen it.
    static func took(_ command: NSEvent) { keys = ((command.timestamp, nil), keys.last) }

    /// The rest of what was typed somewhere else right before this key, the card's. (Whether `watch` sees a key before the
    /// card or after it is up to macOS.)
    private static func elsewhere(before event: NSEvent) -> ConnectionCardPlan.Rest? {
        let key = keys.last.at < event.timestamp ? keys.last : keys.before, taken = takenAt
        takenAt = event.timestamp
        return key.at > taken && key.rest?.runs(at: event.timestamp) == true ? key.rest : nil
    }

    private static func isReturn(_ event: NSEvent) -> Bool { event.keyCode == 36 || event.keyCode == 76 }
    /// Return and Tab: they end what is being typed.
    private static func isEnd(_ event: NSEvent) -> Bool { [36, 76, 48].contains(event.keyCode) }

    /// The characters of a key press: its own, or put together with the accent before it. An accent with nothing after it
    /// (Return) is typed as itself; Backspace takes it away. Empty: nothing yet.
    private func characters(_ event: NSEvent) -> String {
        let own = event.characters ?? ""
        if dead == 0, !own.isEmpty { return own }
        if event.keyCode == 51 { dead = 0; return "" }
        let end = Self.isEnd(event), s = AuthPrompt.typed(keyCode: end ? 49 : event.keyCode, end ? [] : event.modifierFlags, dead: &dead)
        if s == nil { dead = 0 }
        var a = ConnectionCardPlan.Ahead()
        if a.type(s ?? own) { return a.text }
        if dead == 0 { NSSound.beep() }
        return ""
    }

    /// A key that writes something. Not Space: it presses a button.
    private static func isLetter(_ event: NSEvent) -> Bool {
        guard let c = event.characters?.unicodeScalars.first?.value else { return false }
        return c > 0x20 && c != 0x7F && !(0xF700...0xF8FF).contains(c)
    }

    /// ⌘⌫, ⌥⌫, ⌃U: by the letter, or by the key's place where the layout has no Latin one.
    static func clears(_ event: NSEvent) -> Bool {
        let held = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if event.keyCode == 51 { return held == .command || held == .option }
        return held == .control && (event.characters == "\u{15}" || isKey(event, "u") || event.keyCode == 32 && event.charactersIgnoringModifiers?.first?.isASCII != true)
    }

    /// What was typed on a page without a field. `SessionTerminalHost` counts what its terminal took before there was a card.
    var refused: ConnectionCardPlan.Rest?
    private func refuse(_ event: NSEvent) {
        refused = Self.typed(refused, event)
    }
    /// The rest after a key that nothing here took. A dead key (´ ^) has no characters yet, and is one as well.
    static func typed(_ rest: ConnectionCardPlan.Rest?, _ event: NSEvent) -> ConnectionCardPlan.Rest? {
        let isLetter = event.modifierFlags.isDisjoint(with: [.command, .control]) ? isLetter(event) || isAccent(event) : pastes(event)
        return event.keyCode == 53 ? nil : .refused(rest, isLetter: isLetter, isReturn: isReturn(event), at: event.timestamp)
    }
    /// Other keys have no characters either and type nothing: Globe, Dictation, the one that changes the input source.
    private static func isAccent(_ event: NSEvent) -> Bool {
        guard event.characters?.isEmpty == true else { return false }
        var dead: UInt32 = 0
        _ = AuthPrompt.typed(keyCode: event.keyCode, event.modifierFlags, dead: &dead)
        return dead != 0
    }
    static func pastes(_ event: NSEvent) -> Bool { event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command && isKey(event, "v") }
    /// The page is another one than what was being typed ahead for: the rest of that is swallowed.
    private var rest: ConnectionCardPlan.Rest?
    /// Typed for the session this one replaced, whose first page was up at once.
    func inherit(_ typed: ConnectionCardPlan.Rest) { rest = .latest(rest, typed) }
    /// The same, for who takes the card down.
    var halfTyped: ConnectionCardPlan.Rest? { model.ahead != nil ? model.aheadRest : .latest(rest, refused, model.half) }

    /// The password's first letters, while the server has not asked for it yet.
    private func type(ahead event: NSEvent) -> NSEvent? {
        switch event.keyCode {
        case 53: dead = 0; model.aheadRest = nil; keyDown(with: event)
        case 48: break
        case 51 where dead == 0: model.ahead?.delete()
        case 36 where dead == 0, 76 where dead == 0: model.ahead?.enter()
        default:
            let s = characters(event)
            if !s.isEmpty, model.ahead?.type(s) != true { NSSound.beep() }
            if Self.isEnd(event) { model.ahead?.enter() }
        }
        return nil
    }

    /// The page has text typed before its field had the caret.
    private var keepsAhead = false
    /// The selection in the field is the user's: a press, Shift and an arrow, Select All.
    private var userSelects = false
    /// ⌘A before the field had the caret: done as it has it.
    private var selectsTyped = false

    /// The page has its field, and the caret is not in it yet: SwiftUI takes a moment. Return would say Cancel here.
    private func type(before event: NSEvent) -> NSEvent? {
        keepsAhead = true
        switch event.keyCode {
        case 53: dead = 0; keyDown(with: event)
        case 51 where dead == 0:
            if selectsTyped { model.typed = ""; selectsTyped = false } else if !model.typed.isEmpty { model.typed.removeLast() }
        default:
            if dead != 0 || !Self.isEnd(event) { let s = characters(event); if !s.isEmpty { put(before: s) } }
            if event.keyCode == 48 { model.tab() } else if Self.isEnd(event) { model.submit() }
        }
        return nil
    }

    private func put(before s: String) {
        keepsAhead = true
        var a = ConnectionCardPlan.Ahead()
        if a.type(s) { model.typed = (selectsTyped ? "" : model.typed) + a.text; selectsTyped = false } else { NSSound.beep() }
    }

    private weak var pane: NSView?
    /// Several cards over one window: each a step further down and right, so that every one can be reached.
    private var step = 0
    private var dragMonitor: Any?
    private(set) var isDragged = false

    /// Puts the card where it belongs: centred in `pane`, or — a pane smaller than the card, whose font never shrinks —
    /// over the middle of the pane's window. Called again whenever the pane changes its size or its window. Never a window
    /// of its own (until 6.2 (31)): two windows have two first responders, and the card's took the keys, the pastes and the
    /// focus meant for the pane beside it. And beside the window's content, never in it: that is SwiftUI's view, which shows
    /// a view of ours once and no more after it was somewhere else (6.2 (33): an unseen card with the keyboard).
    func sit(in pane: NSView) {
        guard let window = pane.window, let content = window.contentView else {
            // Hidden with its pane. A pane this card has left for another one has no say.
            if self.pane === pane || superview == nil { put(in: pane, floating: false) }
            return
        }
        self.pane = pane
        // Not laid out yet (0×0 on the first pass): stays where it is, the real size comes at once (review 6.0 (2)).
        let laidOut = pane.bounds.width > 0 && pane.bounds.height > 0
        if !laidOut, superview != nil, self.window != nil { return }
        put(in: pane, floating: laidOut && !ConnectionCardPlan.cardFits(card: Self.cardSize, in: pane.bounds.size), over: content.superview ?? content)
    }

    private func put(in pane: NSView, floating: Bool, over content: NSView? = nil) {
        let home = floating ? content ?? pane : pane
        if superview === home, floating { return }                    // where it is, or where it was dragged to
        let hadKeyboard = hasKeyboard, moved = superview !== home
        // Often called while SwiftUI draws the window (the pane is just put there): said only when it is news.
        if model.floats != floating { model.floats = floating }
        if moved {
            if model.focusOnAppear != hadKeyboard { model.focusOnAppear = hadKeyboard }          // SwiftUI's onAppear runs again in the new place
            let others = home.subviews.compactMap { $0 as? ConnectionCardView }
            step = floating ? (0...).first { n in !others.contains { $0.step == n } }! : 0
            // Under the card being typed in.
            if let busy = others.first(where: \.hasKeyboard), !hadKeyboard { home.addSubview(self, positioned: .below, relativeTo: busy) }
            // Above the content, below the window's own buttons.
            else { home.addSubview(self, positioned: .above, relativeTo: others.last ?? (floating ? pane.window?.contentView : nil)) }
        }
        wearTheme()
        let by = floating ? CGFloat(ConnectionCardPlan.step(step, card: Self.cardSize, in: home.bounds.size)) : 0, down = home.isFlipped ? by : -by
        frame = NSRect(x: (home.bounds.midX - Self.cardSize.width / 2 + by).rounded(), y: (home.bounds.midY - Self.cardSize.height / 2 + down).rounded(),
                       width: Self.cardSize.width, height: Self.cardSize.height)
        if moved, hadKeyboard { takeKeyboard() }
    }

    /// The card being used is in front of the others — moved under it, not it over them: it may hold the first responder.
    private func raise() {
        guard model.floats, let home = superview, let at = home.subviews.firstIndex(of: self) else { return }
        for other in home.subviews[(at + 1)...] where other is ConnectionCardView { home.addSubview(other, positioned: .below, relativeTo: self) }
    }

    /// Everything but the band and the buttons under it: the track, the titles, the margins.
    private func isGround(_ p: NSPoint) -> Bool {
        let up = isFlipped ? bounds.height - p.y : p.y
        return up > 10 + 20 + 30 + ConnectionCardContent.slotGap + CardBand.size.band || up < 30 || p.x < 38 || p.x > bounds.width - 38
    }

    /// Out of the way of what it covers. Not by SwiftUI's gesture: that one now and then never saw a first drag, and measures
    /// in the card itself, which moves with the pointer.
    private func drag(from press: NSEvent) {
        endDrag()
        guard let window, let home = superview else { return }
        let at = home.convert(press.locationInWindow, from: nil), start = at
        let grab = NSPoint(x: at.x - frame.minX, y: at.y - frame.minY)
        dragMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp]) { [weak self, weak home] event in
            guard let self else { return event }
            if let home, superview === home, event.window === window {
                let at = home.convert(event.locationInWindow, from: nil)
                if hypot(at.x - start.x, at.y - start.y) >= 3 { isDragged = true }
                if isDragged { setFrameOrigin(NSPoint(x: max(0, min(home.bounds.width - frame.width, at.x - grab.x)), y: max(0, min(home.bounds.height - frame.height, at.y - grab.y)))) }
            }
            if event.type == .leftMouseUp { endDrag() }
            return event
        }
    }

    private func endDrag() {
        if let dragMonitor { NSEvent.removeMonitor(dragMonitor) }
        dragMonitor = nil; isDragged = false
    }

    // MARK: - keyboard

    /// Who had the keyboard when the card asked for it. The caret gets into its field a moment later: somebody else who took
    /// the keyboard meanwhile keeps it. A field that was taken away leaves it with the window itself.
    private weak var asked: NSResponder?
    private func mayFocus() -> Bool {
        guard let window, let now = window.firstResponder else { return true }
        return hasKeyboard || now === window || now === asked
    }

    /// Whether the keyboard is in this card (a field's editor, a control, or
    /// the card itself).
    var hasKeyboard: Bool {
        guard let responder = window?.firstResponder else { return false }
        if responder === self { return true }
        if let editor = responder as? NSTextView, let owner = editor.delegate as? NSView {
            return owner.isDescendant(of: self)
        }
        if let view = responder as? NSView { return view.isDescendant(of: self) }
        return false
    }

    /// The keyboard is in the card, or with nobody since its field was answered.
    var isMine: Bool { hasKeyboard || model.keepsKeys && window != nil && window?.firstResponder === window }

    /// The keyboard is on its way here: this is the pane in front, and the terminal under the card has it and hands it on, or
    /// nobody has it (a tab just opened, or put in another one's place). What is typed now is typed for this page; let go, its
    /// first letter would be lost.
    private var isNext: Bool {
        guard let window, let pane, let now = window.firstResponder, now === window || (now as? NSView).map({ pane.isDescendant(of: $0) }) == true,
              let front = Self.paneInFront() else { return false }
        return pane.isDescendant(of: front)
    }
    /// The chosen pane's view (`AppModel`).
    static var paneInFront: () -> NSView? = { nil }

    /// Asked for while it was in no window (Reconnect in a Files tab): taken as it comes into one, from nobody else.
    var claimsKeyboard = false

    /// Gives the card the keyboard: the page's field, or the card itself (so
    /// Return and Escape answer the page). False without a window.
    @discardableResult
    func takeKeyboard() -> Bool {
        guard let window else { return false }
        raise()
        if model.hasField {
            if !(hasKeyboard && window.firstResponder is NSTextView) {
                asked = window.firstResponder
                model.focusOnAppear = true          // the page may not be drawn yet: a field sees no change it was born with
                model.focusRequest &+= 1
            }
            return true
        }
        if window.firstResponder === self { return true }
        return window.makeFirstResponder(self)
    }

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { model.onFocus?() }
        // A click on the tab's chip or header gives the keyboard to the card. On a page with a field it belongs in the
        // field: on the card itself typing would beep and Return would cancel. Not from in here: the window is mid-change.
        if ok, model.hasField {
            DispatchQueue.main.async { [weak self] in if let self, self.model.hasField, self.window?.firstResponder === self { self.takeKeyboard() } }
        }
        return ok
    }

    /// The card has the keyboard on a page without a field. Escape closes;
    /// Return answers the page's SAFE choice (Cancel on the host key — trust
    /// takes a deliberate click — Close on a failure, nothing while
    /// connecting); nothing else does anything, and nothing may fall through
    /// to `super`, whose next responder is the terminal view.
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53:
            model.escape()
        case 36, 76:
            switch model.page {
            case .progress: NSSound.beep()
            case .failure(_, _, _, let plan): model.send(plan.returnKey == .tryAgain ? .tryAgain : .close)
            case .waiting: model.send(.tryAgain)
            case .question where model.entry.busy: NSSound.beep()
            case .question, .certificate: model.send(.answer(.cancel))
            }
        default:
            NSSound.beep()
        }
    }

    /// Escape from inside a field arrives here up the responder chain.
    override func cancelOperation(_ sender: Any?) { model.escape() }

    /// An action nobody in the card handles stops here instead of walking on
    /// into the terminal view (`nextResponder`).
    override func doCommand(by selector: Selector) {}

    override func tryToPerform(_ action: Selector, with object: Any?) -> Bool {
        responds(to: action) ? super.tryToPerform(action, with: object) : false
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }

    // The next responder is the terminal under it: its menu, or a press for a program that takes the mouse.
    override func rightMouseDown(with event: NSEvent) {}
    override func rightMouseDragged(with event: NSEvent) {}
    override func rightMouseUp(with event: NSEvent) {}
    override func otherMouseDown(with event: NSEvent) {}
    override func otherMouseDragged(with event: NSEvent) {}
    override func otherMouseUp(with event: NSEvent) {}
    override func mouseDragged(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}
}

/// The card is gone in the middle of a password (a key opened the session, or a saved password the desktop): what is still
/// typed of it is kept from the terminal, or the shell gets it with its Return. Ends by itself.
final class StrayKeys {
    private var rest: ConnectionCardPlan.Rest
    private var monitor: Any?
    /// nil once a press or Escape has ended it.
    var running: ConnectionCardPlan.Rest? { monitor == nil ? nil : rest }

    /// `isTarget`: the keys of this window go where they must not.
    @discardableResult init(_ rest: ConnectionCardPlan.Rest, while isTarget: @escaping (NSWindow) -> Bool) {
        self.rest = rest
        // Holds itself until it ends.
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .keyDown]) { event in
            guard event.type == .keyDown, let window = event.window, event.keyCode != 53, isTarget(window) else { self.end(); return event }
            guard self.rest.takes(at: event.timestamp, isReturn: event.keyCode == 36 || event.keyCode == 76) else { self.end(); return event }
            // Not its own: ⌃C, a menu's key. It is typing all the same.
            if !event.modifierFlags.isDisjoint(with: [.command, .control]), !ConnectionCardView.pastes(event) { return event }
            NSSound.beep()
            return nil
        }
    }

    func end() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

extension NSView {
    /// The event is on this view or something in it, and not on what lies over it (another pane's connection card).
    func isPressed(by event: NSEvent) -> Bool { hit(by: event) != nil }

    /// What of this view it is on. Nothing while a sheet is over the window: a monitor sees the presses the window refuses.
    func hit(by event: NSEvent) -> NSView? {
        guard let window, event.window === window, window.attachedSheet == nil, let content = window.contentView,
              let hit = (content.superview ?? content).hitTest(event.locationInWindow), hit.isDescendant(of: self) else { return nil }
        return hit
    }
}

/// The SwiftUI side of the card: four slots at fixed heights, top to
/// bottom — the stage track, two title lines, the band (a field and its red
/// line, a fingerprint, a spinner or a message) and the button row — the
/// same on every page (the user's layout, 6.0 (10)).
struct ConnectionCardContent: View {
    @ObservedObject var model: ConnectionCardModel

    var body: some View {
        VStack(spacing: Self.slotGap) {
            if model.webTrack {
                StageTrack(nodes: StageTrack.webNodes, current: model.stage == .connect ? 0 : 1, failed: isFailure)
            } else if let nodes = model.filesTrack {
                StageTrack(nodes: nodes.map(StageTrack.node(for:)),
                           current: FilesPlan.cardIndex(model.stage, in: nodes), failed: isFailure)
            } else if let nodes = model.desktopTrack {
                StageTrack(nodes: nodes.map(StageTrack.node(for:)),
                           current: DesktopPlan.index(model.stage, in: nodes), failed: isFailure)
            } else {
                StageTrack(current: model.stage, failed: isFailure)
            }
            titles
                .frame(height: Self.titlesHeight, alignment: .top)
            // Not `.id(pageID)`-swapped: replacing the whole page re-created
            // the glass and flickered between steps (the user, 2026-10-09).
            // Pages switch in place, without animation; the entry page
            // resets its own text on `pageID`.
            pageBody
                .transaction { $0.animation = nil }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 20)
        .frame(width: ConnectionCardView.cardWidth)
        // `popupChrome` adds 10 pt each side around this frame.
        .frame(height: model.fixedHeight.map { $0 - 20 }, alignment: .top)
        .contentShape(Rectangle())
        .onTapGesture { model.onTap?() }
        .onExitCommand { model.escape() }
        .popupChrome()
        // Over the window: the ground the veil gives it in a pane, and nothing of the panes showing through.
        .background {
            if model.floats {
                RoundedRectangle(cornerRadius: 24)
                    .fill(Color(nsColor: Theme.termBackgroundNS.blended(withFraction: 0.45, of: .black) ?? .black))
                    .shadow(color: .black.opacity(0.5), radius: 8)
                    .padding(10)
            }
        }
    }

    /// The space between two slots.
    static let slotGap: CGFloat = 12

    private var isFailure: Bool {
        if case .failure = model.page { return true }
        return false
    }

    /// Two lines on every page (15 pt semibold title, 12 pt secondary line,
    /// centred): the host's name — "user@name" on the password page — and
    /// "SSH address:port" under it; the bastion's while the question is the
    /// jump host's. What used to be a third line lives elsewhere: a changed
    /// key or certificate is the red title itself, "compare the fingerprint"
    /// is the fingerprint's tooltip, a challenge's words are its field's
    /// placeholder, a failure's message and "Connecting…" are the band's.
    @ViewBuilder private var titles: some View {
        VStack(spacing: 3) {
            switch model.page {
            case .progress, .waiting:
                title(model.header.title)
                secondary(model.header.subtitle)
            case .question(let prompt):
                let name = prompt.viaJump ? prompt.host : model.header.title
                let endpoint = prompt.viaJump ? String(localized: "jump host for \(prompt.tabHost)") : model.header.subtitle
                switch prompt.step {
                case .hostKey(let question):
                    let host = prompt.viaJump ? question.target : name
                    switch question.conflict {
                    case .changed?:
                        title(String(localized: "Host key CHANGED"), red: true)
                        secondary("\(host) · \(endpoint)")
                    case .typeChanged?:
                        title(String(localized: "Host key TYPE changed"), red: true)
                        secondary("\(host) · \(endpoint)")
                    case nil:
                        title(host)
                        secondary(endpoint)
                    }
                case .password(let account):
                    title(ConnectionCardPlan.passwordTitle(account: account, name: name))
                    secondary(endpoint)
                case .challenge(let text, _):
                    // The server's question is the second line — cut at its
                    // START, so the question itself (its end) stays in view;
                    // the whole of it on hover (review 6.0 (11): as the
                    // field's placeholder a Duo-style list of options was lost).
                    title(name)
                    if let question = Self.challengeQuestion(text) {
                        Text(question).font(.system(size: 12)).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.head)
                            .help(question)
                    } else {
                        secondary(endpoint)
                    }
                case .username:
                    title(name)
                    secondary(endpoint)
                }
            case .failure(let heading, _, _, _):
                // A failure's title is always the old card's red (card J).
                title(heading, red: true)
                secondary(model.header.subtitle)
            case .certificate(let question):
                if question.changed {
                    title(String(localized: "Certificate CHANGED"), red: true)
                    secondary("\(model.header.title) · \(question.server)")
                } else {
                    title(model.header.title)
                    secondary(question.server)
                }
            }
        }
    }

    /// A challenge's words as one line (the worker already turned its line
    /// breaks into blanks — `SSHWorker.printable`), runs of blanks folded;
    /// nil when the server sent none.
    static func challengeQuestion(_ text: String) -> String? {
        let folded = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return folded.isEmpty ? nil : folded
    }

    /// The title slot: one title line and one 12 pt line.
    static let titlesHeight: CGFloat = {
        let probe = NSHostingView(rootView: VStack(spacing: 3) {
            Text(verbatim: "Ag").font(.system(size: 15, weight: .semibold))
            Text(verbatim: "Ag").font(.system(size: 12))
        })
        return ceil(probe.fittingSize.height)
    }()

    private func title(_ text: String, red: Bool = false) -> some View {
        Text(text).font(.system(size: 15, weight: .semibold)).lineLimit(1).truncationMode(.middle)
            .foregroundStyle(red ? Color(nsColor: SheepAlert.destructiveRed) : Color.primary)
    }

    private func secondary(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
    }

    @ViewBuilder private var pageBody: some View {
        switch model.page {
        case .progress(let text):
            CardPage(content: {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(text).font(.system(size: 12)).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .frame(height: CardPage<EmptyView, EmptyView>.fieldHeight)
            }, buttons: {
                CardButton(String(localized: "Cancel"), role: .neutral, help: String(localized: "Cancel the connection (Esc)")) { model.escape() }
            })
        case .question(let prompt):
            if case .hostKey(let question) = prompt.step {
                if question.conflict != nil {
                    ChangedHostKeyPage(model: model, question: question).id(model.pageID)      // `confirming` is this key's
                } else {
                    HostKeyPage(model: model, question: question)
                }
            } else {
                EntryPage(model: model, prompt: prompt)
            }
        case .certificate(let question):
            CertificatePage(model: model, question: question)
        case .waiting:
            CardPage(content: { Color.clear }, buttons: {
                CardButton(String(localized: "Connect"), role: .green, help: String(localized: "Return")) { model.send(.tryAgain) }
            })
        case .failure(_, let message, _, let plan):
            // Apple's order: the dismiss left of the action; the default
            // (Try Again, Return) rightmost.
            CardPage(content: {
                Text(message)
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).lineLimit(3)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity)
                    .frame(height: CardPage<EmptyView, EmptyView>.bandHeight)
                    .help(message)
            }, buttons: {
                ForEach(plan.buttons.indices, id: \.self) { index in
                    switch plan.buttons[index] {
                    case .openKnownHosts:
                        CardButton(String(localized: "Open Known Hosts…"), role: .accent, help: String(localized: "Review the saved key")) { model.send(.openKnownHosts) }
                    case .tryAgain:
                        CardButton(String(localized: "Try Again"), role: .green, help: String(localized: "Return")) { model.send(.tryAgain) }
                    default:
                        CardButton(String(localized: "Close"), role: .neutral, help: String(localized: "Close this message")) { model.send(.close) }
                    }
                }
            })
        }
    }
}

/// The last two slots of a card page: the band (one fixed height — the text
/// entry with its always-laid-out red line, the tallest — content at its
/// top) and the button row (equal-width capsules across the column; a lone
/// button is half the column, centred).
struct CardPage<Content: View, Buttons: View>: View {
    @ViewBuilder let content: () -> Content
    @ViewBuilder let buttons: () -> Buttons

    /// The text entry's own height (field + red line): the band.
    static var bandHeight: CGFloat { CardBand.size.band }
    /// The field box alone: a fingerprint or a spinner is drawn this tall,
    /// on the field's line.
    static var fieldHeight: CGFloat { CardBand.size.field }

    var body: some View {
        VStack(spacing: ConnectionCardContent.slotGap) {
            content()
                .frame(maxWidth: .infinity)
                .frame(height: Self.bandHeight, alignment: .top)
            ButtonRow { buttons() }
                .frame(height: 30)
        }
    }
}

/// Measured once from the real `PopupTextEntry`, so the band can never
/// drift from the field it holds.
@MainActor enum CardBand {
    static let size: (band: CGFloat, field: CGFloat) = {
        let entry = NSHostingView(rootView: PopupTextEntry(placeholder: "Ag", secure: true, text: .constant(""),
                                                           focusTrigger: 0, onSubmit: {}))
        let line = NSHostingView(rootView: Text(verbatim: "Ag").font(.system(size: 10)))
        let band = ceil(entry.fittingSize.height)
        // PopupTextEntry: the box, 8 pt, then the 10 pt status line.
        return (band, band - 8 - ceil(line.fittingSize.height))
    }()
}

/// The buttons across the content column, equal widths; one button alone
/// is half the column, centred.
struct ButtonRow: Layout {
    static let spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? 0, height: subviews.map { $0.sizeThatFits(.unspecified).height }.max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let count = CGFloat(max(subviews.count, 2))
        let width = (bounds.width - Self.spacing * (count - 1)) / count
        let total = width * CGFloat(subviews.count) + Self.spacing * CGFloat(subviews.count - 1)
        var x = bounds.midX - total / 2
        for subview in subviews {
            subview.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading,
                          proposal: ProposedViewSize(width: width, height: bounds.height))
            x += width + Self.spacing
        }
    }
}

/// One capsule button of the card's row — the popup's TrustButtonStyle in
/// its fills (neutral / accent / green / caution), as wide as `ButtonRow`
/// gives it.
struct CardButton: View {
    /// `danger`: the old card's red (the dangerous-command card's Send).
    enum Role { case neutral, accent, green, caution, danger }
    let title: String
    let role: Role
    let help: String
    /// Waiting for the server's answer: a small spinner in place of the
    /// label, same size and colour, button off.
    let busy: Bool
    let action: () -> Void

    init(_ title: String, role: Role, help: String, busy: Bool = false, action: @escaping () -> Void) {
        self.title = title; self.role = role; self.help = help; self.busy = busy; self.action = action
    }

    var body: some View {
        Button(action: action) {
            // The label keeps its place (invisible) so the capsule is the
            // same size; the spinner sits over it.
            // 0.7: three buttons in a long language (fr / ru) still read whole.
            Text(title).lineLimit(1).minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity).padding(.horizontal, 8)
                .opacity(busy ? 0 : 1)
                .overlay {
                    if busy { ProgressView().controlSize(.small).environment(\.colorScheme, .dark) }
                }
        }
            .buttonStyle(style)
            .focusable(false)
            .help(help)
    }

    private var style: TrustButtonStyle {
        switch role {
        case .neutral: return TrustButtonStyle(fill: Color.primary.opacity(0.12), foreground: .primary)
        case .accent: return TrustButtonStyle(fill: Theme.accent, foreground: .white)
        case .green: return TrustButtonStyle()
        case .caution: return TrustButtonStyle(fill: Color(nsColor: SheepAlert.cautionYellow), foreground: .white)
        case .danger: return TrustButtonStyle(fill: Color(nsColor: SheepAlert.destructiveRed), foreground: .white)
        }
    }
}

/// Username / password / challenge: AuthPromptView's field and buttons. No
/// `.keyboardShortcut` here — in a window with several panes a Return
/// shortcut would answer this card from another pane's terminal; Return is
/// the field's `onSubmit`, Escape the card's.
private struct EntryPage: View {
    @ObservedObject var model: ConnectionCardModel
    let prompt: ConnectionPrompt

    var body: some View {
        CardPage(content: {
            // The content column's width, like the buttons under it (6.0 (10)).
            PopupTextEntry(placeholder: placeholder, secure: prompt.isSecure, text: $model.typed,
                           focusTrigger: model.focusRequest, focusOnAppear: model.focusOnAppear, mayFocus: { model.mayFocus?() ?? true },
                           error: localizedNote(prompt.plan?.note), saves: offersSave ? $model.savesLogin : nil,
                           onSubmit: model.submit) { focused in
                if focused { model.onFocus?() }
            }
            .disabled(model.entry.busy)
            .id(model.pageID)
        }, buttons: {
            CardButton(String(localized: "Cancel"), role: .neutral, help: String(localized: "Cancel the connection (Esc)")) { model.escape() }
            CardButton(submitTitle, role: .green, help: String(localized: "Return"), busy: model.entry.busy, action: model.submit)
        })
#if DEBUG
        // Screenshot runs only (compiled out of Release): SHEEPTERM_DEBUG_CARD_TYPE=<text>
        // types it into the FIRST password page and presses Connect through the real path.
        .onAppear {
            guard case .password = prompt.step, let value = Self.debugType.withLock({ v -> String? in defer { v = nil }; return v })
            else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { model.typed = value; model.submit() }
        }
#endif
    }
#if DEBUG
    private static let debugType = Mutex<String?>(ProcessInfo.processInfo.environment["SHEEPTERM_DEBUG_CARD_TYPE"])
#endif

    private var offersSave: Bool { if case .password = prompt.step { return model.desktopTrack != nil }; return false }

    private var submitTitle: String {
        if case .submit(let title)? = prompt.plan?.returnKey {
            switch title {
            case "Connect": return String(localized: "Connect")
            case "Continue": return String(localized: "Continue")
            default: return title
            }
        }
        return prompt.isSecure ? String(localized: "Connect") : String(localized: "Continue")
    }

    /// The shared plan's red line, from the string catalog (see
    /// `ConnectionStage.localizedLabel`).
    private func localizedNote(_ note: String?) -> String? {
        switch note {
        case "Wrong password": return String(localized: "Wrong password")
        case "Not accepted — try again": return String(localized: "Not accepted — try again")
        default: return note
        }
    }

    private var placeholder: String {
        switch prompt.step {
        case .username: return String(localized: "Username")
        case .password: return String(localized: "Password")
        case .challenge(_, let secure):
            // The server's words are the second title line, not this.
            return secure ? String(localized: "Answer (hidden)") : String(localized: "Answer")
        case .hostKey: return ""
        }
    }
}

/// HostKeyPromptView's block and buttons, plus "Connect Once" (trusted for
/// this session, nothing written).
private struct HostKeyPage: View {
    @ObservedObject var model: ConnectionCardModel
    let question: SSHWorker.HostKeyQuestion

    var body: some View {
        let base64 = question.fingerprint.hasPrefix("SHA256:") ? String(question.fingerprint.dropFirst(7)) : question.fingerprint
        CardPage(content: {
            CardFingerprint(label: "\(HostKeyPromptView.keyTypeLabel(question.keyType)) · SHA256", lines: [base64],
                            help: String(localized: "First connection — compare the fingerprint before you trust it."))
        }, buttons: {
            // Apple's order (the user's call, 2026-10-10): the alternative
            // (Connect Once) at the far left, then Cancel immediately left of
            // the main action (Trust & Connect). Trust is green and takes a
            // deliberate click — Return and Escape answer Cancel (the card's
            // keyDown) and no button takes the keyboard's focus.
            CardButton(String(localized: "Connect Once"), role: .caution,
                       help: String(localized: "Connect this time only — the key is not saved and the next connection asks again")) { model.send(.answer(.trustOnce)) }
            CardButton(String(localized: "Cancel"), role: .neutral,
                       help: String(localized: "Don't trust this key — the connection is cancelled and nothing is saved (Return / Esc)")) { model.send(.answer(.cancel)) }
            CardButton(String(localized: "Trust & Connect"), role: .green, help: String(localized: "Save this key to known_hosts and connect")) { model.send(.answer(.trust)) }
        })
    }
}

/// A host key that does not match the pin in the user's known_hosts (an HA
/// pair's other box, a reinstalled device — or a man-in-the-middle). Cancel
/// is the safe answer and what Return / Esc give (the card's keyDown); "Trust
/// This Key Too" takes a click AND a second, explicit confirmation, and adds
/// the key BESIDE the old one (both boxes of an HA pair then connect quietly).
private struct ChangedHostKeyPage: View {
    @ObservedObject var model: ConnectionCardModel
    let question: SSHWorker.HostKeyQuestion
    @State private var confirming = false

    var body: some View {
        let base64 = question.fingerprint.hasPrefix("SHA256:") ? String(question.fingerprint.dropFirst(7)) : question.fingerprint
        CardPage(content: {
            if confirming {
                Text("Only if this host is an HA pair or you know its key was replaced. Both keys will be trusted for \(question.target).")
                    .font(.system(size: 12))
                    .foregroundStyle(Color(nsColor: SheepAlert.destructiveRed))
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    // The host's name is the sentence's end: shrink, never cut it.
                    .minimumScaleFactor(0.75)
                    .frame(maxHeight: .infinity)
            } else {
                CardFingerprint(label: "\(HostKeyPromptView.keyTypeLabel(question.keyType)) · SHA256", lines: [base64], danger: true,
                                help: question.conflict == .typeChanged
                                    ? String(localized: "The host key TYPE has changed since you trusted it.")
                                    : String(localized: "The host key has CHANGED since you trusted it."))
            }
        }, buttons: {
            if confirming {
                CardButton(String(localized: "Back"), role: .neutral,
                           help: String(localized: "Back to the key")) { confirming = false }
                CardButton(String(localized: "Trust Both Keys"), role: .caution,
                           help: String(localized: "Add this key to known_hosts beside the one already pinned, and connect")) { model.send(.answer(.trust)) }
            } else {
                CardButton(String(localized: "Trust This Key Too…"), role: .caution,
                           help: String(localized: "For an HA pair or a replaced key: keep the pinned key and add this one")) { confirming = true }
                CardButton(String(localized: "Cancel"), role: .neutral,
                           help: String(localized: "Don't trust this key — the connection is cancelled and nothing is saved (Return / Esc)")) { model.send(.answer(.cancel)) }
            }
        })
    }
}

/// A web tab's certificate: HostKeyPage's layout and buttons — the
/// fingerprint as two lines of colon pairs (a SHA-256 in hex is too long for
/// one), Connect Once / Cancel / Trust & Connect. Return and Escape answer
/// Cancel (the card's keyDown), never Trust.
private struct CertificatePage: View {
    @ObservedObject var model: ConnectionCardModel
    let question: WebCertificateQuestion

    var body: some View {
        let lines = question.noKey ? (String(localized: "No key this time —"), String(localized: "it had one when you trusted it.")) : WebTrust.displayLines(question.fingerprint)
        CardPage(content: {
            CardFingerprint(label: question.noKey ? String(localized: "KEY") : "SHA-256", lines: [lines.0, lines.1], danger: question.changed,
                            help: question.changed ? String(localized: "The certificate has CHANGED since you trusted it.")
                                                   : String(localized: "Untrusted certificate — compare the fingerprint before you trust it."))
        }, buttons: {
            CardButton(String(localized: "Connect Once"), role: .caution,
                       help: String(localized: "Open this time only — nothing is saved and the next visit asks again")) { model.send(.answer(.trustOnce)) }
            CardButton(String(localized: "Cancel"), role: .neutral,
                       help: String(localized: "Don't trust this certificate — nothing is loaded or saved (Return / Esc)")) { model.send(.answer(.cancel)) }
            if question.canTrust {
                CardButton(String(localized: "Trust & Connect"), role: .green,
                           help: question.changed ? String(localized: "Replace the trusted certificate with this one and open the page")
                                                  : String(localized: "Remember this certificate for this host and open the page")) { model.send(.answer(.trust)) }
            }
        })
    }
}

/// A fingerprint on the field's line, the field's height: its kind in a
/// small chip, then the value in monospace (one line for SSH, two for a
/// certificate's hex). Red edge for a key or certificate that changed; the
/// advice ("compare … before you trust it") is the tooltip.
private struct CardFingerprint: View {
    let label: String
    let lines: [String]
    var danger = false
    let help: String

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.08)))
                .fixedSize()
            VStack(alignment: .leading, spacing: 1) {
                ForEach(lines.indices, id: \.self) { Text(lines[$0]) }
            }
            .font(.system(size: lines.count > 1 ? 10.5 : 12, weight: .medium, design: .monospaced))
            .lineLimit(1).minimumScaleFactor(0.75)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 10)
        .frame(height: CardPage<EmptyView, EmptyView>.fieldHeight)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.07)))
        .overlay(RoundedRectangle(cornerRadius: 10)
            .stroke(danger ? Color(nsColor: SheepAlert.destructiveRed).opacity(0.7) : Color.primary.opacity(0.14), lineWidth: 1))
        .help(help)
    }
}

/// The stage track: one capsule split into a segment per stage — Connect ·
/// Host key · User · Password · Terminal — each a 12 pt glyph, the current
/// one also naming itself. Passed segments in the icon's frost at 45 %, the
/// current one full frost with a white glow, future glyphs grey; a failure
/// paints the current segment red (card J, 6.0 (10)).
struct StageTrack: View {
    struct Node {
        let label: String
        let symbol: String
    }
    /// A web tab's track: Connect · Certificate · Page.
    static let webNodes = [Node(label: String(localized: "Connect"), symbol: ConnectionStage.connect.symbol),
                           Node(label: String(localized: "Certificate"), symbol: "key.fill"),
                           Node(label: String(localized: "Page"), symbol: "globe")]

    /// A Files tab's node: the SSH stage's own, "Files" for the last.
    static func node(for files: FilesPlan.CardNode) -> Node {
        let stage: ConnectionStage
        switch files {
        case .connect: stage = .connect
        case .hostKey: stage = .hostKey
        case .user: stage = .user
        case .password: stage = .password
        case .files: return Node(label: String(localized: "Files"), symbol: "folder.fill")
        }
        return Node(label: stage.localizedLabel, symbol: stage.symbol)
    }

    static func node(for desktop: DesktopPlan.Node) -> Node {
        switch desktop {
        case .connect: return webNodes[0]
        case .certificate: return webNodes[1]
        case .user: return node(for: .user as FilesPlan.CardNode)
        case .password: return node(for: .password as FilesPlan.CardNode)
        case .desktop: return Node(label: String(localized: "Desktop"), symbol: "display")
        }
    }

    let nodes: [Node]
    let current: Int
    let failed: Bool
    /// The muted blue of the app icon's ring.
    private static let frost = Color(red: 0.36, green: 0.53, blue: 0.69)

    init(current: ConnectionStage, failed: Bool) {
        nodes = ConnectionStage.allCases.map { Node(label: $0.localizedLabel, symbol: $0.symbol) }
        self.current = current.rawValue
        self.failed = failed
    }

    init(nodes: [Node], current: Int, failed: Bool) {
        self.nodes = nodes
        self.current = current
        self.failed = failed
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(nodes.indices, id: \.self) { segment($0) }
        }
        .padding(3)
        .background(Capsule().fill(Theme.ink.opacity(0.06)))
        .frame(maxWidth: .infinity)
    }

    private func segment(_ index: Int) -> some View {
        let stage = nodes[index]
        let isCurrent = index == current
        let fill: Color = isCurrent ? (failed ? Color(nsColor: SheepAlert.destructiveRed) : Self.frost)
            : index < current ? Self.frost.opacity(0.45) : .clear
        let glow: Color = isCurrent ? (failed ? Color(nsColor: SheepAlert.destructiveRed).opacity(0.45) : Theme.ink.opacity(0.25)) : .clear
        // 6.1 (12), the owner: "ทำไมรูปทรงไม่กลมเหมือนกันและขนาดไม่เท่ากัน" — every
        // glyph is fitted into one box (`glyph`), and a stage without its label
        // is a circle of one size (`dot`), whatever the symbol's own width.
        return HStack(spacing: 6) {
            Image(systemName: stage.symbol)
                .resizable()
                .scaledToFit()
                .fontWeight(.semibold)
                .frame(width: Self.glyph, height: Self.glyph)
                .foregroundStyle(index <= current ? Color.white : Theme.dimText)
            if isCurrent {
                Text(stage.label)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .fixedSize()
            }
        }
        .padding(.horizontal, isCurrent ? 10 : 0)
        .frame(minWidth: Self.dot, minHeight: Self.dot)
        .background(Capsule().fill(fill).shadow(color: glow, radius: 4))
        .help(stage.label)
    }

    /// Every stage glyph's box, and the diameter of a stage shown without its label.
    static let glyph: CGFloat = 13
    static let dot: CGFloat = 26
}

/// Fills the session's terminal view while a card is up: the veil (the
/// terminal keeps rendering underneath), with the card centred on it — or
/// over the window, when the pane is too small for it. Reports size and
/// window changes so the host can move the card between the two.
final class ConnectionOverlayView: NSView {
    var onGeometryChange: (() -> Void)?
    /// A click on the veil, for a card that is not a `ConnectionCardView`
    /// (the dangerous-command question).
    var onVeilClick: (() -> Void)?
    /// Posted when a veil goes up, comes down or moves to another view: the
    /// pane tree veils the margin round the terminal to match (`PaneVeil`).
    static let veilDidChange = Notification.Name("SheepTerm.ConnectionOverlayView.veilDidChange")
    static let veilColor = NSColor.black.withAlphaComponent(0.45)

    weak var card: ConnectionCardView?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = Self.veilColor.cgColor
        autoresizingMask = [.width, .height]
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        NotificationCenter.default.post(name: Self.veilDidChange, object: self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// A click on the veil goes to the card, never to the terminal under it.
    override func mouseDown(with event: NSEvent) {
        card?.takeKeyboard()
        onVeilClick?()
    }

    override func rightMouseDown(with event: NSEvent) {}
    override func rightMouseDragged(with event: NSEvent) {}
    override func rightMouseUp(with event: NSEvent) {}
    override func otherMouseDown(with event: NSEvent) {}
    override func otherMouseDragged(with event: NSEvent) {}
    override func otherMouseUp(with event: NSEvent) {}
    override func mouseDragged(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { onGeometryChange?() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onGeometryChange?()
    }
}

/// The stage track's labels, from the string catalog: `ConnectionCardPlan.swift`
/// is shared with the Windows build (root `Package.swift`) and keeps its
/// English `label` for the harness, so the localized spelling lives here.
extension ConnectionStage {
    var localizedLabel: String {
        switch self {
        case .connect: return String(localized: "Connect")
        case .hostKey: return String(localized: "Host key")
        case .user: return String(localized: "User")
        case .password: return String(localized: "Password")
        case .terminal: return String(localized: "Terminal")
        }
    }
}


#if DEBUG
/// Screenshot runs only (compiled out of Release): SHEEPTERM_DEBUG_CARD_GALLERY=<png>
/// opens one window of sample cards (sample data) over a dimmed backdrop and
/// writes it to that file.
enum ConnectionCardGallery {
    static func show(writingTo path: String) {
        let header = ConnectionCardHeader(title: "core-sw1", subtitle: "SSH 192.0.2.10:22")
        func prompt(_ step: ConnectionPrompt.Step, rejected: Bool = false, jump: Bool = false) -> ConnectionPrompt {
            var p = ConnectionPrompt(step: step, host: jump ? "bastion" : "core-sw1", viaJump: jump, tabHost: "core-sw1", fallbackText: "")
            p.rejected = rejected
            return p
        }
        func desktop(rejected: Bool) -> ConnectionPrompt {
            var p = ConnectionPrompt(step: .password(account: "admin@win-srv1"), host: "win-srv1", viaJump: false, tabHost: "win-srv1", fallbackText: "")
            p.rejected = rejected; return p
        }
        let key = SSHWorker.HostKeyQuestion(host: "192.0.2.10", port: 22, keyType: "ssh-ed25519",
                                            fingerprint: "SHA256:Xq3v9Lk2bWmT7pR1nA8sYc4eHd0uJf6gZo5iKw2ElQ")
        var changed = SSHWorker.HostKeyQuestion(host: "192.0.2.10", port: 22, keyType: "ssh-ed25519",
                                                fingerprint: "SHA256:p0Rt7mQ2xVb9Lc4nE1sKd8yHa3uJf6gWo5iZw2TlNe")
        changed.conflict = .changed
        let samples: [(ConnectionStage, ConnectionCardPage, Bool)] = [
            (.connect, .progress(String(localized: "Connecting…")), false),
            (.hostKey, .question(prompt(.hostKey(key))), false),
            (.hostKey, .question(prompt(.hostKey(changed))), false),
            (.user, .question(prompt(.username)), false),
            (.password, .question(prompt(.password(account: "admin@core-sw1"))), false),
            (.password, .question(prompt(.password(account: "admin@core-sw1"), rejected: true)), false),
            (.password, .question(prompt(.challenge(text: "Enter a passcode or select one of the following options: 1. Duo Push to XXX-XXX-1234 2. Phone call to XXX-XXX-1234 Passcode or option (1-2):", secure: false))), false),
            (.password, .question(prompt(.password(account: "admin@bastion"), jump: true)), false),
            (.password, .failure(title: String(localized: "Authentication failed"), message: "The server refused the password for admin.",
                                 hostKeyProblem: false, plan: ConnectionCardPlan.failure(at: .password, offersKnownHosts: false, offersTryAgain: true)), false),
            (.hostKey, .certificate(WebCertificateQuestion(server: "https://192.0.2.1", fingerprint: String(repeating: "4f9a12c73e88b10d", count: 4),
                                                           changed: false, canTrust: true)), true),
            (.password, .question(desktop(rejected: false)), false),
            (.password, .question(desktop(rejected: true)), false),
        ]
        let size = ConnectionCardView.cardSize
        // Then the dangerous-command card (card J, 6.0 (11)): SSH, serial, telnet.
        let guards = [("core-sw1", "reload"), ("Console · usbserial-A10K", "write erase"), ("fw-lab", "show interfaces status ; reload ; show interfaces brief detail")]
        let columns = 2, gap: CGFloat = 16
        let rows = (samples.count + guards.count + columns - 1) / columns
        let frame = NSRect(x: 0, y: 0, width: CGFloat(columns) * (size.width + gap) + gap,
                           height: CGFloat(rows) * (size.height + gap) + gap)
        let root = NSView(frame: frame)
        root.wantsLayer = true
        root.layer?.backgroundColor = Theme.termBackgroundNS.blended(withFraction: 0.45, of: .black)?.cgColor
        for (index, sample) in samples.enumerated() {
            let model = ConnectionCardModel(header: sample.2 ? ConnectionCardHeader(title: "fw.lab.example", subtitle: "https://192.0.2.1") : header)
            model.fixedHeight = size.height
            model.stage = sample.0
            model.page = sample.1
            model.webTrack = sample.2
            if case .question(let p) = sample.1, p.tabHost == "win-srv1" {
                model.header = ConnectionCardHeader(title: "win-srv1", subtitle: "RDP 192.0.2.20:3389")
                model.desktopTrack = DesktopPlan.track(rdp: true, asksUser: true); model.savesLogin = p.rejected
            }
            if case .question(let p) = sample.1 { model.entry = ConnectionCardPlan.Entry(question: p.planQuestion) }
            let host = NSHostingView(rootView: ConnectionCardContent(model: model))
            let col = index % columns, row = index / columns
            host.frame = NSRect(x: gap + CGFloat(col) * (size.width + gap),
                                y: frame.height - CGFloat(row + 1) * (size.height + gap),
                                width: size.width, height: size.height)
            root.addSubview(host)
        }
        for (offset, sample) in guards.enumerated() {
            let index = samples.count + offset
            let host = NSHostingView(rootView: CommandGuardCardContent(title: sample.0, command: sample.1, answer: { _ in }, tap: {}))
            let col = index % columns, row = index / columns
            host.frame = NSRect(x: gap + CGFloat(col) * (size.width + gap),
                                y: frame.height - CGFloat(row + 1) * (size.height + gap),
                                width: size.width, height: size.height)
            root.addSubview(host)
        }
        let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: frame.width, height: frame.height),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = Theme.renderAppearance
        window.contentView = root
        window.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            root.layoutSubtreeIfNeeded()
            if let rep = root.bitmapImageRepForCachingDisplay(in: root.bounds) {
                root.cacheDisplay(in: root.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
            try? "\(window.windowNumber)".write(toFile: path + ".wid", atomically: true, encoding: .utf8)
            // The measured slots, for the Windows card to match.
            let track = NSHostingView(rootView: StageTrack(current: .password, failed: false)).fittingSize
            try? "card \(size) track \(track) titles \(ConnectionCardContent.titlesHeight) band \(CardBand.size)"
                .write(toFile: path + ".metrics", atomically: true, encoding: .utf8)
            // Then the page with no tab (the sheep-cloud): the main window's number.
            AppModel.shared.closeCurrentWorkspace()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                if let main = NSApp.windows.first(where: { $0 !== window && $0.isVisible && $0.frame.width > 400 }) {
                    try? "\(main.windowNumber)".write(toFile: path + ".main.wid", atomically: true, encoding: .utf8)
                }
            }
        }
    }
}
#endif

/// The pane of a tab without a terminal (Files, Remote Desktop) while its card is up: `ConnectionCardView.sit` places the
/// card in it or over the window, as `SessionTerminalHost` has it done.
final class FilesCardBox: NSView {
    let card: ConnectionCardView

    init(card: ConnectionCardView) {
        self.card = card
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        card.sit(in: self)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        card.sit(in: self)
        guard let window, card.claimsKeyboard else { return }
        card.claimsKeyboard = false
        DispatchQueue.main.async { [card, weak window] in if let window, card.window === window, window.firstResponder === window { card.takeKeyboard() } }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// A click beside the card is a click on the pane: the card is what takes keys there.
    override func mouseDown(with event: NSEvent) { card.takeKeyboard() }
}
