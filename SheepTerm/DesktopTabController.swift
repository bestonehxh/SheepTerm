import AppKit
import SheepRemote

/// A Remote Desktop tab (RDP, VNC): the far screen fills the pane, nothing over it. Connecting uses the SSH tab's card
/// — certificate, user, password — and a password never leaves before the certificate question is settled.
@MainActor
final class DesktopTabController {
    private(set) var host: Host
    let view = DesktopPaneView()
    var onStatus: ((String) -> Void)?
    var onFocus: (() -> Void)?
    /// Close on the card's failure page: the tab goes.
    var onCloseTab: (() -> Void)?
    /// The desktop came up, with the login that opened it (nil password = none was needed).
    var onConnected: ((Host, String?) -> Void)?
    var knownDesktops = KnownDesktops(url: HostStore.knownDesktopsURL)

    /// In memory only.
    private var login: DesktopLogin
    /// The saved login as it is now, asked at every connect: a credential corrected in between counts at once.
    var savedLogin: ((Host) -> (user: String?, password: String?))?
    /// The far end turned this login down: a password remembered from this run is forgotten.
    var onRefused: ((Host) -> Void)?
    /// Save was ticked, and the far end has accepted the password typed with it: keep it. Returns the credential.
    var onSave: ((Host, String) -> UUID?)?
    /// The password on its way was typed with Save ticked.
    private var trustedOnce: String?
    private var link: RemoteLink?
    /// Bumped by every connect: an event of an older attempt is dropped.
    private var generation = 0
    private(set) var isUp = false
    /// Logged in, and nothing to see yet: the card says so instead of a black pane.
    private var loading = false
    /// The graphics pipeline failed once here: the older pictures from now on.
    private var plainPictures = false
    /// A Mac's High Performance: in how many strips its screen comes as video. 0 = without.
    private var videoStrips = 1, videoTries = 0
    /// A Mac that has just sent video may turn everybody away for a quarter of a minute.
    private var redialUntil = Date.distantPast
    /// Where video was offered and did not come, a router or a firewall is in the way: not tried again before the next launch.
    private static var noVideo = DesktopPlan.VideoMemory()
    /// The login this connection came up with, for the one attempt that follows by itself when its pictures fail.
    private var used: String?
    /// A question is on the card, and its answer still counts when the server has hung up meanwhile.
    private var asking = false
    /// It is the one about the key: no password has left yet.
    private var keyQuestion = false
    /// A Mac's key the user said yes to: kept once the Mac has shown that the key is its own.
    private var toKeep: String?
    private var closed = false
    /// Swallows what is still typed for the card as the desktop comes up.
    private var stray: StrayKeys?

    private var isRDP: Bool { host.kind == .rdp }
    private var label: String { host.kind.badge }

    private(set) lazy var card: ConnectionCardView = {
        let address = SSHWorker.printable("\(host.address):\(host.port)"), title = SSHWorker.printable(host.name.isEmpty ? host.address : host.name)
        let card = ConnectionCardView(header: ConnectionCardHeader(title: title, subtitle: "\(label) \(address)"))
        card.model.desktopTrack = DesktopPlan.track(rdp: isRDP, asksUser: !host.username.isEmpty)
        card.onFocus = { [weak self] in self?.onFocus?() }
        return card
    }()

    /// `password` = one typed in the form.
    init(host: Host, password: String?) {
        self.host = host; login = DesktopLogin(password: password)
        view.desktop.setAccessibilityLabel(host.name.isEmpty ? host.address : host.name)
        view.desktop.onFocus = { [weak self] in self?.onFocus?() }
        view.desktop.onResize = { [weak self] in self?.fitPane() }
    }

    // MARK: connect

    /// Reopened at launch: nothing is dialled until Connect.
    func wait(onConnect: @escaping () -> Void) {
        view.show(card); card.show(stage: .connect, page: .waiting) { _ in onConnect() }
    }

    /// Asked for by the user: everything is tried anew.
    func connect() { videoStrips = 1; videoTries = 0; redialUntil = .distantPast; dialAgain() }
    /// Reconnect: as Try Again, a user name typed on the card that never logged in is asked for again.
    func connectAgain() {
        if !wasUp, login.again() { host.username = "" }
        connect()
    }
    private var wasUp = false
    /// The host for the next launch: without such a name.
    var hostToKeep: Host { var h = host; if !wasUp, login.typedUser { h.username = "" }; return h }
    private func dialAgain() {
        guard !closed else { return }
        unproven()                                                    // Reconnect while the login is out
        drop(); generation += 1
        let attempt = generation
        host.username = login.refresh(user: host.username, saved: savedLogin?(host))
        progress(String(localized: "Connecting…"), stage: .connect)
        onStatus?(String(localized: "connecting to \(host.address)…"))
        // An RDP desktop is made to the pane's size, which a tab has only once it is laid out.
        view.whenSized { [weak self] size in guard let self, attempt == self.generation else { return }; self.dial(size) }
    }

    private func dial(_ pane: CGSize) {
        let engine: any RemoteEngine
        if Self.noVideo.isNone(host) { videoStrips = 0 }
        if isRDP {
            let s = DesktopPlan.size(pane: pane, backing: view.window?.backingScaleFactor ?? 2)
            var c = RDPClient.Config(host: host.address, user: host.username, password: login.password, width: s.width, height: s.height, scale: s.scale); c.graphics = !plainPictures
            engine = RDPClient(c)
        } else { engine = RFBClient(user: host.username, password: login.password, trustsMacLogin: login.trustsMacLogin(known: knownDesktops.trustsMacLogin(host.address, host.port)),
                                    provesItself: (trustedOnce ?? knownDesktops.fingerprint(host.address, host.port)) != nil, videoStrips: videoStrips) }
        #if DEBUG
        if let say = Self.debugTrace { (engine as? RDPClient)?.trace = say; view.desktop.onPaste = { say("paste: \($0)") } }
        #endif
        let link = RemoteLink(host: host.address, port: host.port, engine: engine), attempt = generation, desktop = view.desktop
        self.link = link; desktop.link = link
        link.onEvent = { [weak self] event in
            if case .picture = event { return desktop.pictureArrived() }
            if case .pointer = event { return desktop.pointerArrived() }
            DispatchQueue.main.async { guard let self, attempt == self.generation else { return }; self.handle(event) }
        }
        // Wi-Fi swapped under the desktop: the same watcher as SSH and Telnet, or the last picture stands there for minutes.
        link.onSocket = { fd, wake in
            let watcher = SessionPathWatcher(); watcher.start(local: SessionPathWatcher.localAddress(of: fd), wake: wake)
            return RemoteLink.Watch(lost: { watcher.lostConnection() }, stop: { watcher.stop() })
        }
        link.start()
    }

    private func handle(_ event: RemoteLink.Event) {
        switch event {
        case .picture, .pointer: break
        case .certificate(let fingerprint):
            switch DesktopPlan.trust(fingerprint, saved: knownDesktops.fingerprint(host.address, host.port), once: trustedOnce) {
            case .go: link?.trust()                                  // asked nothing: the link is there
            case .ask(let changed): askCertificate(fingerprint, changed: changed)
            }
        case .login(let need): askLogin(user: need == .userAndPassword, rejected: false) { [weak self] in
            guard let self else { return }
            if let link = self.link { link.login(user: self.host.username, password: self.login.password ?? "") } else { self.connect() } }
        case .ready:
            loading = true; used = login.password
            if let k = toKeep, k == link?.engine.fingerprint { knownDesktops.trust(k, host.address, host.port) }
            toKeep = nil
            if let vnc = link?.engine as? RFBClient, vnc.loginSent { knownDesktops.noteVNC(macLogin: vnc.usedMacLogin, host.address, host.port) }
            progress(String(localized: "Loading the desktop…"), stage: .terminal)
            onStatus?("\(label.lowercased()) · \(host.username.isEmpty ? "" : host.username + "@")\(host.address)")
            // Without NLA the desktop comes up before anyone has checked the password: it may be wrong, so it is not kept.
            let checked = DesktopPlan.checked(nla: (link?.engine as? RDPClient)?.usedNLA, sent: link?.engine.loginSent == true)
            // Before the recent is noted: it names the credential, and so a host saved nowhere finds it next time.
            if checked, login.saves, let password = login.password, let id = onSave?(host, password) { host.credentialID = id }
            wasUp = true
            onConnected?(host, checked ? login.password : nil)
            login.up(checked: checked)
        case .shown:
            isUp = true; loading = false; redialUntil = .distantPast
            let hadKeyboard = card.isMine || view.window?.firstResponder === view.desktop, rest = card.isMine ? card.halfTyped : nil
            // At once, not when it ends: a second tab to this Mac may be told nothing of its video meanwhile.
            if link?.videoWorked == true { Self.noVideo.ended(host, blocked: false, worked: true) }
            // The card is used again for the next connection: what is left on it would go out there as the password.
            card.model.ahead = nil
            view.showDesktop(); view.desktop.start()
            if hadKeyboard { view.window?.makeFirstResponder(view.desktop) }
            if let rest {
                stray = StrayKeys(rest) { [weak self] window in
                    guard let self, isUp, view.window === window else { return false }
                    return window.firstResponder === view.desktop || window.firstResponder === window
                }
            }
        case .clipboard(let text):
            // Only while this desktop is the one being used: a background tab must not swap what ⌘V pastes.
            guard !text.isEmpty, view.window?.isKeyWindow == true, view.window?.firstResponder === view.desktop else { return }
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string); view.desktop.farCopied()
        case .copied: view.desktop.farCopied()
        case .ended(let why, let refused):
            if (link?.engine as? RDPClient)?.graphicsFailed == true, !plainPictures {
                plainPictures = true; let same = used; drop(); if login.password == nil, let same { login.typed(password: same) }
                return connect()
            }
            // Rectangles come again only on a new connection, and a Mac needs a moment before it takes one.
            if let link, let v = link.videoEnd {
                videoTries = link.videoLasted ? 0 : videoTries + 1; videoStrips = DesktopPlan.video(after: v == .blocked ? .blocked : v == .unreadable ? .unreadable : .stopped, strips: videoStrips, worked: link.videoWorked, tries: videoTries)
                Self.noVideo.ended(host, blocked: v == .blocked && !link.videoRefused && !link.videoCutOff, worked: link.videoWorked)
                redialUntil = Date() + 40; return redial(after: 1.2)
            }
            if !refused, !asking, !isUp, !loading, Date() < redialUntil { return redial(after: 2) }
            if !refused { unproven() }
            let wasUp = isUp || loading, vnc = link?.engine as? RFBClient, end = DesktopPlan.end(wasUp: wasUp, refused: refused, asking: asking); drop()
            if end == .keepQuestion { login.hungUp(asMac: keyQuestion ? nil : vnc?.usedMacLogin); return }
            if end == .askLogin { onRefused?(host); login.turnedDown(user: host.username, asMac: vnc?.usedMacLogin); return askLogin(user: isRDP && host.username.isEmpty, rejected: true, why: DesktopPlan.refusal(SSHWorker.printable(why))) { [weak self] in self?.connect() } }
            fail(at: wasUp ? .terminal : nil, wasUp ? String(localized: "Disconnected") : String(localized: "Connection failed"), why)
        }
    }

    /// Again by itself, with the login that worked a moment ago.
    private func redial(after wait: Double) {
        let same = used; drop(); if login.password == nil, let same { login.typed(password: same) }
        generation += 1; let attempt = generation; progress(String(localized: "Loading the desktop…"), stage: .terminal)
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in guard let self, attempt == self.generation else { return }; self.dialAgain() }
    }

    // MARK: card

    private func put(_ stage: ConnectionStage, _ page: ConnectionCardPage, busyCancel: (() -> Void)? = nil, _ action: @escaping (ConnectionCardAction) -> Void) {
        keyQuestion = false; if case .certificate = page { keyQuestion = true }
        if case .question = page { asking = true } else if case .certificate = page { asking = true } else { asking = false }
        // The keyboard goes with what is on screen: hiding the desktop would hand it to a neighbour.
        let had = view.window?.firstResponder === view.desktop
        // Typed there a moment ago: its Return must not press a button nobody has read.
        if had {
            card.refused = .latest(stray?.running, view.desktop.lastKey.map { .init(at: $0.time, isReturn: $0.isReturn) },
                                   view.desktop.hasMarkedText() ? .init(at: ProcessInfo.processInfo.systemUptime, isReturn: false) : nil)
        }
        view.show(card); card.show(stage: stage, page: page, busyCancel: busyCancel) { [weak self] a in
            // Any answer closes the question: what goes wrong after it is a failure to show.
            self?.asking = false; action(a)
        }
        if had { card.takeKeyboard() }
    }
    private func progress(_ text: String, stage: ConnectionStage) { put(stage, .progress(text)) { [weak self] _ in self?.cancel() } }
    private func cancel() { unproven(); drop(); fail(String(localized: "Connection failed"), String(localized: "cancelled")) }
    /// The password went out and no answer came, or nobody waited for one.
    private func unproven() { if !isUp, !loading, link?.gaveLogin == true { login.unproven() } }
    private func fail(at stage: ConnectionStage? = nil, _ title: String, _ why: String) {
        generation += 1; onStatus?("disconnected")
        let plan = ConnectionCardPlan.failure(at: stage ?? card.stage, offersKnownHosts: false, offersTryAgain: true)
        put(plan.stage, .failure(title: title, message: SSHWorker.printable(why), hostKeyProblem: false, plan: plan)) { [weak self] action in
            guard let self else { return }
            guard case .tryAgain = action else { self.onCloseTab?(); return }
            // The next name has not been in: `wasUp` spoke for this one.
            if self.login.again() { self.host.username = ""; self.wasUp = false }
            self.connect()
        }
    }
    private func askCertificate(_ fingerprint: String, changed: Bool) {
        let q = WebCertificateQuestion(server: "\(label) \(host.address):\(host.port)", fingerprint: fingerprint, changed: changed, canTrust: true, noKey: fingerprint == RFBClient.noProof)
        put(.hostKey, .certificate(q)) { [weak self] action in
            guard let self else { return }
            guard case .answer(let reply) = action else { self.cancel(); return }
            switch reply {
            case .trust where !self.isRDP: self.trustedOnce = fingerprint; self.toKeep = fingerprint
            case .trust: self.trustedOnce = fingerprint; self.knownDesktops.trust(fingerprint, self.host.address, self.host.port)
            case .trustOnce: self.trustedOnce = fingerprint; self.toKeep = nil
            default: self.toKeep = nil; self.drop(); self.fail(String(localized: "Connection failed"), String(localized: "Certificate not trusted")); return
            }
            self.progress(String(localized: "Connecting…"), stage: .hostKey); if let link = self.link { link.trust() } else { self.connect() }
        }
    }
    private func askLogin(user: Bool, rejected: Bool, why: String? = nil, then: @escaping () -> Void) {
        func question(_ step: ConnectionPrompt.Step) -> ConnectionPrompt {
            var p = ConnectionPrompt(step: step, host: host.address, viaJump: false, tabHost: host.address, fallbackText: ""); p.rejected = rejected; p.why = why; return p
        }
        let busy: () -> Void = { [weak self] in self?.cancel() }
        if user { card.model.desktopTrack = DesktopPlan.track(rdp: isRDP, asksUser: true) }
        if user, host.username.isEmpty {
            return put(.user, .question(question(.username)), busyCancel: busy) { [weak self] action in
                guard let self, case .answer(.text(let name)) = action else { self?.cancel(); return }
                self.host.username = name
                // VNC asks on: its password may not have been meant for the Mac login.
                if self.login.named(name), self.isRDP { return then() }
                self.askLogin(user: true, rejected: false, then: then)
            }
        }
        put(.password, .question(question(.password(account: "\(host.username)@\(host.address)"))), busyCancel: busy) { [weak self] action in
            guard let self, case .answer(.text(let typed)) = action else { self?.cancel(); return }
            self.login.typed(password: typed, save: self.card.model.savesLogin); then()
        }
    }

    /// The window or the split changed: the desktop gets the pane's new size instead of being stretched into it.
    private func fitPane() {
        guard isUp, isRDP, let link, let window = view.window else { return }
        let s = DesktopPlan.size(pane: view.desktop.bounds.size, backing: window.backingScaleFactor)
        link.run { $0.resize(width: s.width, height: s.height, scale: s.scale) }
    }

    func sendControlAltDelete() { if isUp { view.desktop.sendControlAltDelete() } }
    func sendWindowsKey() { if isUp { view.desktop.sendWindowsKey() } }

    #if DEBUG
    /// Protocol steps and clipboard messages by number and size, never contents.
    static var debugTrace: (@Sendable (String) -> Void)?
    /// For SHEEPTERM_DEBUG_DESKTOP_STATS: size, codecs, traffic and paints; never contents.
    func pictureStats(_ then: @escaping @Sendable (String) -> Void) {
        let paints = view.desktop.paints
        link?.run { e in if let r = e as? RDPClient { then("\(r.fb.width)x\(r.fb.height) \(r.codecs) updates \(r.updates) paints \(paints) \(r.bytes / 1024) KB, busy \(Int(r.busy * 1000)) ms, slowest \(Int(r.slowest * 1000)) ms, reply \(r.replies == 0 ? 0 : Int(r.waited * 1000) / r.replies) ms x \(r.replies), resets \(r.resets), \(r.log.joined(separator: ", "))") } }
    }
    #endif

    // MARK: end

    private func drop() {
        if link?.videoWorked == true { Self.noVideo.ended(host, blocked: false, worked: true) }
        isUp = false; loading = false; used = nil; link?.stop(); link = nil; view.desktop.stop(); view.desktop.link = nil
    }
    func close() { closed = true; generation += 1; drop(); view.showDesktop() }
}

extension DesktopTabController: PaneContent {
    var paneView: NSView { view }
    var keyView: NSView { isUp ? view.desktop : card }
    var hasPrompt: Bool { !isUp }
    var promptHasKeyboard: Bool { !isUp && card.hasKeyboard }
    func focusPrompt() -> Bool { !isUp && card.takeKeyboard() }
    func paneDidHide() {}
    func setPointerNeedsFocus(_ needsFocus: Bool) { view.desktop.pointerNeedsFocus = needsFocus }
    func refreshFocusAppearance() {}
}

/// The pane: the far screen, or the connection card over the terminal's own background.
final class DesktopPaneView: NSView {
    let desktop = RemoteDesktopView(frame: .zero)
    private var box: FilesCardBox?
    private var settling = 0

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        desktop.isHidden = true; desktop.autoresizingMask = [.width, .height]; addSubview(desktop)
        paint()
        NotificationCenter.default.addObserver(self, selector: #selector(paint), name: Theme.terminalThemeDidChange, object: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    @objc private func paint() { layer?.backgroundColor = Theme.nsColor(Theme.currentTerminalTheme.background).cgColor }

    func show(_ card: ConnectionCardView) {
        desktop.isHidden = true
        guard box == nil else { return }
        let b = FilesCardBox(card: card); b.frame = bounds; b.autoresizingMask = [.width, .height]; addSubview(b); box = b
    }
    func showDesktop() { box?.removeFromSuperview(); box = nil; desktop.frame = bounds; desktop.isHidden = false }

    /// Runs `f` with the pane's size once that has settled.
    func whenSized(_ f: @escaping (CGSize) -> Void) {
        settling += 1; look(settling, PaneSettle(), f)
    }
    private func look(_ turn: Int, _ was: PaneSettle, _ f: @escaping (CGSize) -> Void) {
        guard turn == settling else { return }
        var now = was
        if let size = now.sample(ProcessInfo.processInfo.systemUptime, bounds.size, shown: window != nil) { return f(size) }
        let next = now
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.look(turn, next, f) }
    }
}
