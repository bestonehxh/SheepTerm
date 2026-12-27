import Foundation

// What the connection card shows for each outcome of a login (§15) — pure,
// so the harness (`Tests/run.sh tests`) can pin it without SwiftUI: which
// stage, which red line under the field, which buttons, what Return does.
// `ConnectionPromptView` draws from it; `SSHTerminalController` decides
// with it whether a failure offers Try Again. Foundation only and in
// `sharedSources` (root Package.swift): SheepTerm for Windows compiles this
// same file for its card — ARCHITECTURE.md "Shared with Windows".

/// Which login a server refused: the tab's own host, or the jump host in
/// front of it. Set by `SSHWorker` when a session ends on a refused
/// credential; Try Again asks THAT login's password again.
public nonisolated enum RefusedLogin: Sendable, Equatable {
    case target, jumpHost
}

/// Saved passwords the device turned down in one tab, in memory only. Devices lock an account after a few: what is opened from
/// that tab (Reconnect, Duplicate, Split, Open File) asks instead of sending one again. Another password, or the same under a
/// corrected name, goes out; under a name not known yet it does not. Opening the host anew starts without this.
public nonisolated struct RefusedPasswords: Sendable {
    /// `hop`: the jump host that refused it (its endpoint), "" for the tab's own host.
    private var pairs: [(hop: String, user: String, password: String)] = []
    public init() {}
    public mutating func note(user: String, password: String?, hop: String = "") {
        guard let password, !pairs.contains(where: { $0 == (hop, user, password) }) else { return }
        pairs.append((hop, user, password))
    }
    public func has(user: String, password: String, hop: String = "") -> Bool {
        pairs.contains { $0.hop == hop && $0.password == password && (user.isEmpty || $0.user.isEmpty || $0.user == user) }
    }
    /// It got in: no longer refused. The others stay, a saved one that is out of date among them.
    public mutating func worked(_ password: String, hop: String = "") {
        pairs.removeAll { $0.hop == hop && $0.password == password }
    }
    /// The first of these not refused: a saved password that is out of date gives way to the one typed since.
    public func first(of passwords: String?..., user: String, hop: String = "") -> String? {
        passwords.compactMap { $0 }.first { !has(user: user, password: $0, hop: hop) }
    }
}

/// The stage track's nodes, Termius-style: connect → host key → user →
/// password → terminal.
public nonisolated enum ConnectionStage: Int, CaseIterable, Sendable {
    case connect, hostKey, user, password, terminal

    public var label: String {
        switch self {
        case .connect: return "Connect"
        case .hostKey: return "Host key"
        case .user: return "User"
        case .password: return "Password"
        case .terminal: return "Terminal"
        }
    }

    public var symbol: String {
        switch self {
        case .connect: return "cable.connector"
        case .hostKey: return "key.fill"
        case .user: return "person.fill"
        case .password: return "lock.fill"
        case .terminal: return "terminal"
        }
    }
}

public nonisolated enum ConnectionCardPlan {
    /// The pane keeps this much around the card.
    public static let cardMargin: CGFloat = 24
    /// A pane lower than this never holds the card.
    public static let minPaneHeight: CGFloat = 260

    /// Whether the card (one size, every stage) fits in a pane of `pane`;
    /// if not it goes over the middle of the window (`ConnectionCardView.sit`).
    /// One rule for every tab that shows the card.
    public static func cardFits(card: CGSize, in pane: CGSize) -> Bool {
        pane.width >= card.width + cardMargin && pane.height >= max(minPaneHeight, card.height + cardMargin)
    }

    /// Several cards over one window, each reached by itself: how far down and right of the middle the `n`th is (up and left
    /// once there is no more room that way), its buttons always inside the window. Nine panes at most, nine places in the
    /// smallest window.
    public static func step(_ n: Int, card: CGSize, in window: CGSize) -> Int {
        let each = 24, room = max(0, Int(min(window.width - card.width, window.height - card.height) / 2) / each)
        let at = n % (2 * room + 1)
        return (at <= room ? at : room - at) * each
    }

    /// Whether a question from the worker may put a card up. Not after the tab stopped, and not after the user
    /// cancelled the connection: a reply that raced the Cancel click would raise a card for a stopped worker that
    /// nothing ever takes down (review 5.0 (20)). The same rule on Windows.
    public static func acceptsQuestion(stopped: Bool, cancelledByUser: Bool) -> Bool { !stopped && !cancelledByUser }

    /// What becomes of bytes headed for a session while its connection card is up (6.2 (8), Mac bug hunt SSH #1 / #6).
    /// The SSH worker accepts writes from the moment it starts and types them into the shell the moment it opens, so a
    /// password pasted a second time (⌘V on the host-key / Connecting… / Authenticating… page: the card has no paste,
    /// the menu action walks on to the terminal view under it) or keys typed while the card sat in a window of its own landed
    /// on the device's command line, in its history and in the session log. Nothing passes while the card is up — any
    /// page, in the pane or over the window: a typed key beeps; anything else (a paste that got this far, the terminal's
    /// own replies, a focus report as the card takes the keyboard) is dropped without a sound — before the shell opens
    /// nothing needs an answer. The card's own fields are not behind this: their field editor takes paste and typing
    /// itself. The same rule on Windows (58e0ee5) and Linux (b2c426a).
    public enum CardInput: Equatable, Sendable { case pass, refuse, refuseWithBeep }
    public static func outgoing(cardUp: Bool, typed: Bool) -> CardInput {
        guard cardUp else { return .pass }
        return typed ? .refuseWithBeep : .refuse
    }
    /// A paste (⌘V, Edit ▸ Paste, the terminal's menu) reaching the terminal view while the card is up: refused with a
    /// beep, before the planted-clipboard question or Safe Paste could put anything up over the card.
    public static func pasteAllowed(cardUp: Bool) -> Bool { !cardUp }

    /// A button of the card's row, left to right as drawn.
    public enum Button: Equatable, Sendable {
        case cancel
        /// "Connect" (a secret) / "Continue" (a username, a visible answer).
        case submit(String)
        case close
        case tryAgain
        case openKnownHosts
    }

    /// A text question's kind, as the card sees it.
    public enum Question: Equatable, Sendable {
        case username
        case password
        /// keyboard-interactive in the server's words (an OTP, a PIN).
        case challenge(secure: Bool)
    }

    public struct Page: Equatable, Sendable {
        public let stage: ConnectionStage
        /// The red line under the field ("Wrong password"), nil for none.
        public let note: String?
        public let buttons: [Button]
        /// What Return answers on the page.
        public let returnKey: Button

        public init(stage: ConnectionStage, note: String?, buttons: [Button], returnKey: Button) {
            self.stage = stage
            self.note = note
            self.buttons = buttons
            self.returnKey = returnKey
        }
    }

    /// A text question. `rejected`: the server turned down the last answer
    /// on this same connection and lets the user try again — the page is
    /// the same one, its field empty, with the red line.
    /// `why`: the far end's own words for it (Remote Desktop: "too many attempts" is no wrong password).
    public static func question(_ question: Question, rejected: Bool, why: String? = nil) -> Page {
        let secure: Bool
        let stage: ConnectionStage
        switch question {
        case .username: secure = false; stage = .user
        case .password: secure = true; stage = .password
        case .challenge(let hidden): secure = hidden; stage = .password
        }
        let submit = Button.submit(secure ? "Connect" : "Continue")
        return Page(stage: stage, note: rejected ? rejectionNote(question).map { why ?? $0 } : nil,
                    buttons: [.cancel, submit], returnKey: submit)
    }

    /// One question page from the moment it is up until the next page
    /// replaces it. After an answer is submitted the page is `busy`: the
    /// primary button shows a spinner, the field and the button are off
    /// (a second Return / click answers nothing), and only Cancel works —
    /// it cancels the CONNECTION, since the worker already has the answer.
    /// Nothing here clears `busy` but a new page: the card makes a fresh
    /// `Entry` for every page it shows (rejection, next stage, failure) and
    /// takes the card down on a stop, so the spinner cannot stick.
    public struct Entry: Equatable, Sendable {
        public enum Submit: Equatable, Sendable {
            /// Send this to the worker; the page is busy now.
            case send(String)
            /// Nothing usable to send (an empty username / password).
            case refuseEmpty
            /// Already submitted, or not a text question.
            case ignored
        }
        public enum Cancel: Equatable, Sendable {
            /// Answer the question with "cancel" (the worker closes).
            case cancelQuestion
            /// The answer is already with the worker: cancel the connection.
            case cancelConnection
        }

        public let question: Question?
        public private(set) var busy = false

        public init(question: Question?) { self.question = question }

        /// `text` as typed. A username is trimmed; a password is not, but for a line end: it cannot be typed into the field and
        /// comes with a copied line.
        public mutating func submit(_ text: String) -> Submit {
            guard let question, !busy else { return .ignored }
            let value: String
            switch question {
            case .username: value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            case .password, .challenge: value = text.trimmingCharacters(in: .newlines)
            }
            switch question {
            case .username, .password:
                guard !value.isEmpty else { return .refuseEmpty }
            case .challenge:
                break
            }
            busy = true
            return .send(value)
        }

        public func cancel() -> Cancel {
            busy ? .cancelConnection : .cancelQuestion
        }
    }

    /// What is typed between a user name's answer and the password question of the same login: the server takes a moment, and
    /// "name, Tab, password, Return" is typed in one go. Kept for that question, for no other page.
    public struct Ahead: Equatable, Sendable {
        public private(set) var text = ""
        /// Return came too; what is typed after it is nobody's.
        public private(set) var submits = false
        public init() {}
        /// Whether these characters of a key press were taken: no control character, no function key.
        public mutating func type(_ characters: String) -> Bool {
            guard !submits, !characters.isEmpty, characters.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F && !(0xF700...0xF8FF).contains($0.value) }) else { return false }
            if selected { text = "" }
            text += characters; selected = false; return true
        }
        public mutating func delete() { if !submits, !text.isEmpty { if selected { clear() } else { text.removeLast() } } }
        /// ⌘⌫, ⌥⌫ (a hidden field has no words), ⌃U: away with it, as nobody sees what is left.
        public mutating func clear() { if !submits { text = ""; selected = false } }
        /// ⌘A: the next letter replaces it.
        public private(set) var selected = false
        public mutating func select() { if !submits { selected = !text.isEmpty } }
        /// A second Return after the name says nothing.
        public mutating func enter() { if !text.isEmpty { submits = true } }
        /// A page that hides what is typed, asked for the first time.
        public static func fits(_ question: Question?, rejected: Bool) -> Bool {
            switch question {
            case .password?, .challenge(secure: true)?: return !rejected
            default: return false
            }
        }
    }

    /// Somebody types on without looking, over a change of page: what was begun for an earlier page, or for none, is meant for
    /// neither this one nor the shell. All of it goes nowhere until the typing pauses, whatever it is: words are not counted,
    /// as nobody can tell a user name from a password.
    /// Nor is a letter taken back: every key renews it, and only the pause ends it (or a press, or Escape).
    public struct Rest: Equatable, Sendable {
        /// After a Return, a second is enough.
        public static let pause = 1.5, afterReturn = 1.0
        private let until: Double
        public init(at time: Double, isReturn: Bool) { until = time + (isReturn ? Self.afterReturn : Self.pause) }
        public func runs(at time: Double) -> Bool { time < until }
        /// What was typed longest ago may be long over.
        public static func latest(_ rests: Rest?...) -> Rest? { rests.compactMap { $0 }.max { $0.until < $1.until } }
        /// Whether the key goes nowhere.
        public mutating func takes(at time: Double, isReturn: Bool) -> Bool {
            guard runs(at: time) else { return false }
            self = Rest(at: time, isReturn: isReturn)
            return true
        }
        /// A key that no field took and nothing kept. A letter begins a rest, any other only renews it.
        public static func refused(_ rest: Rest?, isLetter: Bool, isReturn: Bool = false, at time: Double) -> Rest? {
            var rest = rest
            return isLetter || rest?.takes(at: time, isReturn: isReturn) == true ? Rest(at: time, isReturn: isReturn) : nil
        }
    }

    /// The red line for a re-asked question. A username is never "wrong"
    /// on its own (servers do not say), so it has none.
    public static func rejectionNote(_ question: Question) -> String? {
        switch question {
        case .username: return nil
        case .password: return "Wrong password"
        case .challenge: return "Not accepted — try again"
        }
    }

    /// The failure page at the stage the connection got to. Try Again is
    /// the default (Return) whenever it is offered; otherwise Return closes.
    public static func failure(at stage: ConnectionStage, offersKnownHosts: Bool, offersTryAgain: Bool) -> Page {
        var buttons: [Button] = [.close]
        if offersKnownHosts { buttons.append(.openKnownHosts) }
        if offersTryAgain { buttons.append(.tryAgain) }
        return Page(stage: stage, note: nil, buttons: buttons, returnKey: offersTryAgain ? .tryAgain : .close)
    }

    /// The password page's title: "user@name" — unless the name already
    /// starts with that login (a host opened from a typed `user@host` is
    /// NAMED "user@host", the tab chip shows it as is), so the card never
    /// says "admin@admin@10.0.0.1". The one place this rule lives.
    public static func passwordTitle(account: String, name: String) -> String {
        guard !account.hasPrefix("@") else { return name }   // a login with no user (VNC)
        let user = account.split(separator: "@", maxSplits: 1).first.map(String.init) ?? account
        guard !user.isEmpty else { return name }
        if name.lowercased().hasPrefix(user.lowercased() + "@") { return name }
        return "\(user)@\(name)"
    }

    /// A failure only the host's settings can fix — the same connection
    /// again fails the same way: an out-of-range port (the host's or its
    /// jump host's, `SSHWorker`'s "invalid port …").
    public static func isConfigurationProblem(_ message: String) -> Bool {
        message.hasPrefix("invalid port ") || (message.hasPrefix("jump host ") && message.contains(": invalid port "))
    }

    /// Whether a failure is worth a Try Again (a fresh connection to the
    /// same host, from the start). Never for a host key that was refused,
    /// changed or revoked — connecting again only raises the same warning —
    /// nor for something only the user's settings can fix (a missing jump
    /// host), nor for the user's own Cancel.
    public static func offersTryAgain(message: String, hostKeyProblem: Bool, configurationProblem: Bool = false) -> Bool {
        if hostKeyProblem || configurationProblem || isConfigurationProblem(message) { return false }
        if message.hasPrefix("connection cancelled") { return false }
        return true
    }
}
