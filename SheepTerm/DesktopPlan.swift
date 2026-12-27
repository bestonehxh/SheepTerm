import CoreGraphics
import Foundation

// Remote Desktop tabs (RDP, VNC): the decisions, pure, so `Tests/run.sh tests` can pin them. The engines are
// `Packages/SheepRemote`; `DesktopTabController` joins the two. ARCHITECTURE.md "Remote Desktop".

public nonisolated enum DesktopPlan {
    /// What a connection that ended leaves on screen. Servers hang up on a slow login: a question the user is still
    /// answering stays, and its answer dials again.
    enum End { case disconnected, askLogin, keepQuestion, failed }
    /// Whether the far end said yes to the login: `nla` = RDP's answer, nil for VNC, where a server may have asked nothing.
    static func checked(nla: Bool?, sent: Bool) -> Bool { nla ?? sent }
    /// Where a login ticked Save goes: the password of the credential it belongs to, or a new one.
    enum Keep: Equatable { case update(UUID), add }
    /// `credential` = the host's own. One that other hosts or web sites use too keeps its password: this login was
    /// accepted by this host alone.
    static func keep(user: String, credential: Credential?, usedElsewhere: Bool) -> Keep {
        guard let credential, !usedElsewhere, credential.websites?.isEmpty != false, credential.username.isEmpty || credential.username == user else { return .add }
        return .update(credential.id)
    }
    /// Whether an entry other than this login's (`owner`) needs the credential's password: another server, or another user on
    /// this one. An entry without a user is any user's.
    static func usedElsewhere(_ credential: Credential, by all: [Host], than host: Host, owner: UUID?, user: String) -> Bool {
        all.contains { h in
            guard h.credentialID == credential.id, h.id != owner || !sameServer(h, host) else { return false }
            let u = credential.username.isEmpty ? h.username : credential.username
            return !sameServer(h, host) || u != user
        }
    }
    /// The entry with the login on it. The name too: an entry without one is anybody's, and would lend this password to every user.
    static func signed(_ owner: Host, user: String, credential: UUID) -> Host? {
        guard owner.credentialID != credential || owner.username.isEmpty && !user.isEmpty else { return nil }
        var h = owner; h.credentialID = credential; if h.username.isEmpty { h.username = user }
        return h
    }
    static func sameServer(_ a: Host, _ b: Host) -> Bool { a.kind == b.kind && a.address.lowercased() == b.address.lowercased() && a.port == b.port }
    /// The saved host a login belongs to: the one the tab was opened from while it still points there, else the
    /// user's own on the same endpoint (its credential's name before its own), else one without a user.
    static func owner(of target: Host, user: String, in saved: [Host], userOf: (Host) -> String) -> Host? {
        let there = saved.filter { sameServer($0, target) }
        return there.first { $0.id == target.id } ?? there.first { userOf($0) == user } ?? there.first { userOf($0).isEmpty }
    }
    /// Its words for a refused login, nil when they add nothing to "Wrong password".
    static func refusal(_ why: String) -> String? { ["", "wrong password", "wrong user name or password"].contains(why) ? nil : String(why.prefix(120)) }
    static func end(wasUp: Bool, refused: Bool, asking: Bool) -> End { wasUp ? .disconnected : refused ? .askLogin : asking ? .keepQuestion : .failed }

    /// A node of the connection card's track.
    public enum Node: Equatable, Sendable { case connect, certificate, user, password, desktop }

    /// RDP has a certificate and a user; VNC only a password, unless the far end is a Mac asking for its login.
    static func track(rdp: Bool, asksUser: Bool) -> [Node] {
        rdp ? [.connect, .certificate, .user, .password, .desktop]
            : asksUser ? [.connect, .user, .password, .desktop] : [.connect, .password, .desktop]
    }
    static func index(_ stage: ConnectionStage, in nodes: [Node]) -> Int {
        let want: Node
        switch stage {
        case .connect: want = .connect
        case .hostKey: want = .certificate
        case .user: want = .user
        case .password: want = .password
        case .terminal: want = .desktop
        }
        return nodes.firstIndex(of: want) ?? 0
    }

    /// The desktop to ask an RDP server for: the pane's real pixels, so every pixel is drawn 1:1 and sharp. A multiple
    /// of four wide (servers round it anyway), within the protocol's 200…8192, and no more pixels than a 5K screen.
    static func size(pane: CGSize, backing: CGFloat) -> (width: Int, height: Int, scale: Int) {
        let maxPixels = 5120.0 * 2880
        var w = Double(pane.width * backing), h = Double(pane.height * backing)
        let k = min(1, (maxPixels / max(1, w * h)).squareRoot()); w *= k; h *= k
        return (min(8192, max(640, Int(w) / 4 * 4)), min(8192, max(480, Int(h) / 2 * 2)), backing >= 1.75 ? 200 : 100)
    }

    /// What to do about a server's certificate. `once` = the one let in for this tab only.
    enum Trust: Equatable { case go, ask(changed: Bool) }
    static func trust(_ fingerprint: String, saved: String?, once: String?) -> Trust {
        if fingerprint == saved || fingerprint == once { return .go }
        return .ask(changed: saved != nil || once != nil)
    }
    enum VideoEnd: String { case blocked, unreadable, stopped }
    /// Which Macs' video cannot get here, until the app quits. Never one whose video has been seen: that was the network.
    struct VideoMemory {
        private var none: Set<String> = [], seen: Set<String> = []
        private static func key(_ h: Host) -> String { "\(h.address.lowercased()):\(h.port)" }
        func isNone(_ h: Host) -> Bool { none.contains(Self.key(h)) }
        mutating func ended(_ h: Host, blocked: Bool, worked: Bool) {
            let k = Self.key(h); if worked { seen.insert(k); none.remove(k) } else if blocked, !seen.contains(k) { none.insert(k) }
        }
    }
    /// A Mac's video ended: in how many strips to try it again, 0 = go on without. Network trouble after pictures is worth another try.
    static func video(after end: VideoEnd, strips: Int, worked: Bool, tries: Int) -> Int {
        switch end {
        case .blocked: 0
        case .unreadable: strips == 1 ? 4 : 0
        case .stopped: worked && tries < 3 ? strips : 0
        }
    }

    /// `rdp://[user@]host[:port]`, `vnc://…`, or `rdp host` / `vnc host[:port]`. A VNC "port" under 100 is a display
    /// number (`:1` = 5901), as every VNC tool reads it. nil = not a remote desktop target.
    @MainActor static func parse(_ text: String) -> Host? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines), lower = trimmed.lowercased()
        for kind in [ConnectionKind.rdp, .vnc] {
            var target: String
            if lower.hasPrefix(kind.rawValue + "://") {
                let rest = trimmed.dropFirst(6); target = String(rest[..<WebAddress.authorityEnd(rest, web: false)])
            } else {
                let words = trimmed.split(whereSeparator: \.isWhitespace)
                guard words.count == 2, words[0].lowercased() == kind.rawValue else { continue }
                target = String(words[1])
                guard WebAddress.queryStart(words[1]) == nil else { return nil }
            }
            // user:password@ — a password in an address is never kept.
            if let at = target.lastIndex(of: "@"), let colon = target[..<at].firstIndex(of: ":") { target = String(target[..<colon]) + String(target[at...]) }
            guard var host = ConnectParser.parse(target, requireHostShape: false, lowestPort: kind.lowestPort) else { return nil }
            // Escapes in a link, as ssh:// reads them (`CORP%5Cbob`).
            if lower.hasPrefix(kind.rawValue + "://"), let user = host.username.removingPercentEncoding { host.username = user }
            host.kind = kind
            host.port = ConnectParser.typedPort(target) ? kind.port(typed: host.port, in: target) : kind.defaultPort
            host.name = host.address
            return host
        }
        return nil
    }
}

extension ConnectionKind {
    /// A screen, not a terminal.
    nonisolated var isRemoteDesktop: Bool { self == .rdp || self == .vnc }
    /// A number typed after the address: for VNC, one under 100 is a display (`:1` = 5901).
    /// `[host]::80` is port 80 itself, as VNC tools write it.
    nonisolated func port(typed n: Int, in text: String = "") -> Int { self == .vnc && n < 100 && !text.contains("]::") ? 5900 + n : n }
    /// VNC's display 0 is written `:0`.
    nonisolated var lowestPort: Int { self == .vnc ? 0 : 1 }
    /// The TCP port a form starts on.
    nonisolated var defaultPort: Int {
        switch self {
        case .telnet: return Host.defaultTelnetPort
        case .rdp: return 3389
        case .vnc: return 5900
        default: return Host.defaultSSHPort
        }
    }
}

/// The certificates trusted with "Trust & Connect", `known_desktops.json`: "host:port" → lowercase hex SHA-256. The
/// remote-desktop twin of known_hosts, kept on this Mac and never synced. A file that cannot be read means every
/// server is asked about again — the safe side — and it is only replaced once the user trusts one.
nonisolated struct KnownDesktops {
    let url: URL
    static func key(_ address: String, _ port: Int) -> String { "\(address.lowercased()):\(port)" }
    private var all: [String: String] { (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:] }
    func fingerprint(_ address: String, _ port: Int) -> String? { all[Self.key(address, port)] }
    /// VNC: how this server took the password last time. A saved login goes to the Mac login (readable by whoever answers)
    /// without a question only where that is not a change.
    func trustsMacLogin(_ address: String, _ port: Int) -> Bool { (!FileManager.default.fileExists(atPath: url.path) || !all.isEmpty) && all["vnc " + Self.key(address, port)] != "password" }
    func noteVNC(macLogin: Bool, _ address: String, _ port: Int) {
        let key = "vnc " + Self.key(address, port), value = macLogin ? "mac" : "password"
        // Not the user's own act: a file that cannot be read is left as it is.
        guard all[key] != value, !FileManager.default.fileExists(atPath: url.path) || !all.isEmpty else { return }
        save(key, value)
    }
    @discardableResult func trust(_ fingerprint: String, _ address: String, _ port: Int) -> Bool {
        save(Self.key(address, port), fingerprint)
    }
    @discardableResult private func save(_ key: String, _ value: String) -> Bool {
        var map = all; map[key] = value
        let e = JSONEncoder(); e.outputFormatting = [.sortedKeys, .prettyPrinted]
        guard let data = try? e.encode(map) else { return false }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        return (try? data.write(to: url, options: .atomic)) != nil
    }
}

/// The login of one Remote Desktop tab, over all its attempts: what is sent by itself, and what is asked again.
nonisolated struct DesktopLogin {
    private(set) var password: String? { didSet { if password == nil { saves = false } } }
    /// Save was ticked for this password. It goes with it: still there for Try Again when it was never sent, gone when it is.
    private(set) var saves = false
    /// The user name was typed on the card, not the host's own: Try Again asks for it again.
    private(set) var typedUser = false
    private var typedPassword: Bool
    /// Turned down: not sent again by itself, each try counts towards a lockout over there. Another name or password is.
    private var refused: [(user: String, password: String?)] = []
    /// VNC: the refused login went the Mac way (true) or as a VNC password; the next try may not change that unasked.
    private var refusedAsMac: Bool?

    /// `password` = one typed in the form.
    init(password: String?) { self.password = password; typedPassword = password != nil }

    /// Before every dial, with the saved login as it is now. Returns the user name to use.
    mutating func refresh(user: String, saved: (user: String?, password: String?)?) -> String {
        guard !typedPassword, let saved else { return user }
        let name = typedUser || saved.user?.isEmpty != false ? user : saved.user!
        password = refused.contains { $0 == (name, saved.password) } ? nil : saved.password
        return name
    }
    mutating func typed(user: Bool = false, password p: String? = nil, save: Bool = false) { if user { typedUser = true }; if let p { password = p; typedPassword = true; saves = save } }
    /// The user name came from the card. True: the password at hand goes with it (RDP: one name, one password); not a pair already refused.
    mutating func named(_ name: String) -> Bool {
        typedUser = true; if refused.contains(where: { $0 == (name, password) }) { password = nil; typedPassword = false }
        return password != nil
    }
    /// Whether the Mac login may go out without a question; `known` = what this server is remembered for. A password typed
    /// earlier was typed for the way the server asked then; one typed after a refused Mac login was typed for that.
    func trustsMacLogin(known: Bool) -> Bool { refusedAsMac == false ? false : known || refusedAsMac == true && typedPassword }
    /// `checked` = the far end said yes to it; RDP without NLA shows its own login screen and says nothing.
    mutating func up(checked: Bool) {
        refusedAsMac = nil; saves = false
        if checked { typedUser = false; refused = [] } else if typedPassword { password = nil; typedPassword = false }
    }
    /// The server hung up while a login question was open; the answer goes to a new connection, the way this one asked.
    mutating func hungUp(asMac: Bool?) {
        guard let asMac else { return }                        // RDP's certificate question: the password never left
        refusedAsMac = asMac; password = nil; typedPassword = false
    }
    /// The password was sent and the connection ended without a yes or a no: a typed one is asked for again.
    mutating func unproven() { if typedPassword { password = nil; typedPassword = false } }
    mutating func turnedDown(user: String, asMac: Bool?) { refused.append((user, password)); refusedAsMac = asMac; password = nil; typedPassword = false }
    /// True: the user name was the card's and goes too.
    mutating func again() -> Bool {
        guard typedUser else { return false }
        password = nil; typedPassword = false; typedUser = false; return true
    }
}

/// When a pane's size can be asked of the far end: usable and unchanged for 0.2 s (a sidebar may still be sliding away),
/// or after a second as it is — a tab behind another has none and gets a usual one.
nonisolated struct PaneSettle {
    private var began: Double?, since = 0.0, size = CGSize.zero
    mutating func sample(_ now: Double, _ s: CGSize, shown: Bool) -> CGSize? {
        if began == nil { began = now; since = now; size = s }
        if s != size { size = s; since = now }
        if shown, s.width >= 200, s.height >= 150, now - since >= 0.2 { return s }
        guard now - began! >= 1 else { return nil }
        return shown && s != .zero ? s : CGSize(width: 1280, height: 800)
    }
}
