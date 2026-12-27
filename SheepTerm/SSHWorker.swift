import Foundation
import Network
#if canImport(AppKit)
import AppKit
#endif
import SheepSSH
import SheepJump
import Synchronization

struct SSHConfig: Sendable {
    var host: String
    var port: Int
    var username: String
    var password: String?
    var mode: CipherMode
    var initialCols: Int
    var initialRows: Int
    /// ForwardAgent: let the remote host reach the local ssh-agent so a
    /// hop from there can use our keys. Off unless the host asks for it —
    /// anyone with root on the far end can use the socket while we sit there.
    var agentForward: Bool = false
    /// Reach the host through this bastion (ProxyJump, `SheepJump`);
    /// nil = straight there.
    var jump: JumpHop? = nil
    /// Port forwards opened once the shell is up (5.0 (49)): loopback
    /// listeners whose connections ride this session (`PortForwarder`).
    var forwards: [ForwardRule] = []
    /// The credential's own SSH key (6.1, Credentials ▸ Key), offered before
    /// the agent's and ~/.ssh/id_*. `identityName` names it in notices.
    var identity: StoredKey? = nil
    var identityName: String = ""
    /// The same for the bastion's credential (`jump`).
    var jumpIdentity: StoredKey? = nil
    var jumpIdentityName: String = ""
    /// Add Host ▸ Authentication (6.1): which keys are offered and whether a
    /// password may follow them. `.automatic` = everything, as before.
    var authMethod: SSHAuthMethod = .automatic
    var jumpAuthMethod: SSHAuthMethod = .automatic
    /// The hops BEFORE `jump`, first hop first (6.1 (34): a bastion behind a
    /// bastion). Empty = `jump` is reached straight from here, as before.
    var earlierJumps: [JumpStep] = []

    /// Every hop, first hop first; the last is `jump`.
    nonisolated var jumpSteps: [JumpStep] {
        guard let jump else { return [] }
        return earlierJumps + [JumpStep(hop: jump, identity: jumpIdentity, identityName: jumpIdentityName, authMethod: jumpAuthMethod)]
    }
}

/// One hop of a route with what its login may use (its credential's key,
/// its Authentication).
nonisolated struct JumpStep: Sendable {
    var hop: JumpHop
    var identity: StoredKey? = nil
    var identityName: String = ""
    var authMethod: SSHAuthMethod = .automatic
}

/// What one run has learnt about a hop (6.1 (48)): a legacy retry built
/// the hops before it AGAIN, and without this each was asked for the same
/// username and password again and tried modern algorithms again — the
/// logins doubled with every level. Since 6.1 (62) a legacy retry reopens
/// only the channel (`reopenTunnel`) and nothing is built twice in a run;
/// this stays as the guard should a rebuild ever come back (it cannot carry
/// a one-time code or a Connect Once key). Lives for one `run`, never stored.
nonisolated struct JumpRouteMemo: Sendable {
    struct Hop: Sendable, Equatable {
        var username = ""
        var password: String?
        var legacy = false
    }
    private var hops: [String: Hop] = [:]
    /// By the hop's PLACE in the chain as well (`depth` = hops up to and
    /// including it): the same address twice in one route (one private IP at
    /// two sites, one bastion under two users) is two hops, and one's
    /// password must never be offered to the other.
    static func key(_ hop: JumpHop, depth: Int) -> String { "\(depth)|\(hop.host.lowercased()):\(hop.port)|\(hop.username)" }
    subscript(hop: JumpHop, depth depth: Int) -> Hop {
        get { hops[Self.key(hop, depth: depth)] ?? Hop() }
        set { hops[Self.key(hop, depth: depth)] = newValue }
    }
    /// The hop's config with what this run already knows put in: a typed
    /// username only where none is configured, a password only for that user.
    func applied(to config: SSHConfig, for hop: JumpHop, depth: Int) -> SSHConfig {
        var config = config
        let known = self[hop, depth: depth]
        if config.username.isEmpty, !known.username.isEmpty { config.username = known.username }
        if let password = known.password, !password.isEmpty, config.username == known.username { config.password = password }
        return config
    }
}

nonisolated extension JumpHop {
    /// The hop as a config the handshake/auth helpers can run.
    func asConfig() -> SSHConfig {
        SSHConfig(host: host, port: port, username: username, password: password,
                  mode: CipherMode(rawValue: cipherPolicy.rawValue) ?? .auto,
                  initialCols: 80, initialRows: 24)
    }
}

/// Runs one SSH session (our own SheepSSH stack) on its own serial queue.
/// The transport, userauth and connection objects are not thread-safe, so
/// every call into them happens on that queue; the UI talks to this class
/// only through the locked buffers and the callback closures.
nonisolated final class SSHWorker: Sendable {
    /// The terminal's input moves into its channel while the backlog is
    /// under this (see the ioLoop).
    static let channelHighWater = 256 * 1024
    /// What Files-tab bridges may leave unsent on the shared socket: two
    /// packets below the terminal's line, so typing always has room.
    static let bridgeUnsentLimit = channelHighWater - 2 * SSHConnection.maxPacket

    private let queue = DispatchQueue(label: "sheepterm.ssh.session")
    private struct State: Sendable {
        var pendingWrites = ByteQueue()
        var pendingResize: (cols: Int, rows: Int)?
        /// The size the channel last accepted, so a redundant request — the
        /// terminal view re-measuring its font without the grid changing —
        /// is dropped here instead of reaching the device as a window-size
        /// change (which every network OS answers with a fresh prompt).
        var appliedResize: (cols: Int, rows: Int)?
        /// True from start() until run() has completed all of its defers.
        /// Kept separate from `running`, which stop() clears immediately.
        var runActive = false
        var running = false
        /// Write end of the self-pipe; -1 when the loop isn't up.
        var wakeFD: Int32 = -1
        /// True while the interactive loop runs: only then can a Files tab
        /// ride this connection (`openChannelBridge`).
        var interactive = false
        var bridges: [SSHChannelBridge] = []
        /// Set when input was discarded because the buffer is full; cleared
        /// by the next accepted write, so one stall produces one notice.
        var writeOverflowNotified = false
        var onData: (@Sendable ([UInt8]) -> Void)?
        var onNotice: (@Sendable (String) -> Void)?
        /// The device's login banner — and a keyboard-interactive round's
        /// name + instruction, a password-change request's words — already
        /// split and made printable (`LoginBanner`): one call per block that
        /// has lines left in the login's budget and was not printed before.
        var onBanner: (@Sendable ([String]) -> Void)?
        /// Fired when a write was refused. A paced paste has to stop: the
        /// pacer counts lines it HANDED OVER, so without this the HUD
        /// reports a full send while the device got a config with holes.
        var onInputDiscarded: (@Sendable () -> Void)?
        var onStatus: (@Sendable (String) -> Void)?
        var onClosed: (@Sendable (String) -> Void)?
        /// Each port forward's state, whenever it changes (5.0 (53)).
        var onForwards: (@Sendable ([ForwardStatus]) -> Void)?
        /// Forwards to stop or restart, asked from the status bar menu.
        var pendingForwardToggles: [(ForwardRule, Bool)] = []
        var passwordPrompt: PasswordPrompt?
        var challengePrompt: ChallengePrompt?
        var usernamePrompt: (@Sendable (String) -> String?)?
        var hostKeyPrompt: HostKeyPrompt?
        var onPasswordWorked: (@Sendable (String, String) -> Void)?
        /// The same for the JUMP host's login — a separate door, so the
        /// bastion's user/password never land in the target's record.
        var onJumpPasswordWorked: (@Sendable (JumpHop, String, String) -> Void)?
        /// The hop being connected and logged into right now (`askingForJumpHost`).
        var jumpInQuestion: JumpHop?
        /// The hop whose login was refused, for Try Again (`refusedLogin == .jumpHost`).
        var refusedJump: JumpHop?
        /// `host:port` of the host whose key was refused (either hop), for
        /// the controller's Known Hosts offer.
        var refusedHost: String?
        /// Which login the server refused, when the session ended on that
        /// (not on a drop, a timeout or the user's Cancel). Try Again asks
        /// that login's password again instead of reusing the refused one.
        var refusedLogin: RefusedLogin?
        /// Logins whose CONFIGURED password (a saved credential, the session
        /// cache) the server refused on this run. A refusal is not undone by
        /// the server hanging up afterwards (its LoginGraceTime while the
        /// "Wrong password" card is up): the session then ends "connection
        /// lost", but Try Again must still ask — reloading the saved password
        /// would send the one the server already refused.
        var configuredRefusedThisRun: [RefusedLogin] = []
        /// This run's hops (`JumpRouteMemo`).
        var routeMemo = JumpRouteMemo()
        /// Fired once per login when the password the session was STARTED
        /// with (a saved credential, the session cache) is refused — the app
        /// stops offering a cached one. Never carries the password.
        var onConfiguredPasswordRefused: (@Sendable (RefusedLogin) -> Void)?
        /// Fired as soon as a username typed at the prompt is known, before
        /// authentication. Without it the controller's `host` kept an empty
        /// username for a key-authenticated session, so every reconnect —
        /// including an unattended automatic one — put the prompt back up.
        var onUsernameResolved: (@Sendable (String) -> Void)?
        /// The device (never a jump host) took the login, by whatever method. The shell may still be refused.
        var onLoggedIn: (@Sendable () -> Void)?
        /// Set when the user dismissed a credential prompt. Reported apart
        /// from a real authentication failure so auto-reconnect does not
        /// re-raise the same prompt three times.
        var authCancelled = false
        /// Set when authentication ended because the TRANSPORT died, not
        /// because a credential was wrong. Telling them apart is what stops a
        /// link that dropped mid-handshake from being blamed on the user.
        var authTransportError: String?
        /// True while `establishJump` runs: every question asked then (its
        /// username, host key, password, challenge) is the BASTION's.
        var askingForJumpHost = false
    }
    private let state = Mutex(State())
    /// Cap on buffered input — a wedged session must not grow it forever.
    ///
    /// Sized ABOVE the app's own paste limit on purpose. At 1 MB it was
    /// smaller than `SafePastePlan.maxBytes`, so a legal 2 MB paste — or any
    /// single-line clipboard over 1 MB, which bypasses Safe Paste entirely —
    /// was refused whole on a perfectly healthy session and reported as if
    /// the connection had stalled.
    private static let maxPendingWrites = SafePastePlan.maxBytes + 1024 * 1024

    var onData: (@Sendable ([UInt8]) -> Void)? {
        get { state.withLock { $0.onData } }
        set { state.withLock { $0.onData = newValue } }
    }
    var onUsernameResolved: (@Sendable (String) -> Void)? {
        get { state.withLock { $0.onUsernameResolved } }
        set { state.withLock { $0.onUsernameResolved = newValue } }
    }
    var onLoggedIn: (@Sendable () -> Void)? {
        get { state.withLock { $0.onLoggedIn } }
        set { state.withLock { $0.onLoggedIn = newValue } }
    }
    private var authCancelled: Bool {
        get { state.withLock { $0.authCancelled } }
        set { state.withLock { $0.authCancelled = newValue } }
    }
    private var authTransportError: String? {
        get { state.withLock { $0.authTransportError } }
        set { state.withLock { $0.authTransportError = newValue } }
    }
    var onNotice: (@Sendable (String) -> Void)? {
        get { state.withLock { $0.onNotice } }
        set { state.withLock { $0.onNotice = newValue } }
    }
    var onBanner: (@Sendable ([String]) -> Void)? {
        get { state.withLock { $0.onBanner } }
        set { state.withLock { $0.onBanner = newValue } }
    }

    var onInputDiscarded: (@Sendable () -> Void)? {
        get { state.withLock { $0.onInputDiscarded } }
        set { state.withLock { $0.onInputDiscarded = newValue } }
    }
    var onStatus: (@Sendable (String) -> Void)? {
        get { state.withLock { $0.onStatus } }
        set { state.withLock { $0.onStatus = newValue } }
    }
    /// Every forward's state (listening, live connections) when it changes;
    /// an empty list once the session is over. Worker queue.
    var onForwards: (@Sendable ([ForwardStatus]) -> Void)? {
        get { state.withLock { $0.onForwards } }
        set { state.withLock { $0.onForwards = newValue } }
    }

    /// Stops or restarts one forward of the live session (taken by the I/O
    /// loop on its next pass). A no-op when no session is up.
    func setForward(_ rule: ForwardRule, enabled: Bool) {
        state.withLock { state in
            guard state.running else { return }
            state.pendingForwardToggles.append((rule, enabled))
            if state.wakeFD >= 0 {
                var byte: UInt8 = 0
                _ = Darwin.write(state.wakeFD, &byte, 1)
            }
        }
    }
    var onClosed: (@Sendable (String) -> Void)? {
        get { state.withLock { $0.onClosed } }
        set { state.withLock { $0.onClosed = newValue } }
    }
    /// Asks the UI for a password; returns nil when the user cancels.
    /// `rejected`: the server refused the last attempt on this same
    /// connection and allows another — the card says "Wrong password".
    typealias PasswordPrompt = @Sendable (_ prompt: String, _ rejected: Bool) -> String?
    var passwordPrompt: PasswordPrompt? {
        get { state.withLock { $0.passwordPrompt } }
        set { state.withLock { $0.passwordPrompt = newValue } }
    }
    /// Asks the UI for a keyboard-interactive challenge. `secure` mirrors
    /// the server's echo flag (password/OTP prompts normally request no echo);
    /// `rejected` as for `passwordPrompt`.
    typealias ChallengePrompt = @Sendable (_ prompt: String, _ secure: Bool, _ rejected: Bool) -> String?
    var challengePrompt: ChallengePrompt? {
        get { state.withLock { $0.challengePrompt } }
        set { state.withLock { $0.challengePrompt = newValue } }
    }
    private var configuredRefusedThisRun: [RefusedLogin] {
        get { state.withLock { $0.configuredRefusedThisRun } }
        set { state.withLock { $0.configuredRefusedThisRun = newValue } }
    }
    /// See `State.refusedLogin`. Read by the controller once the session closed.
    var refusedLogin: RefusedLogin? {
        get { state.withLock { $0.refusedLogin } }
        set { state.withLock { $0.refusedLogin = newValue } }
    }
    var onConfiguredPasswordRefused: (@Sendable (RefusedLogin) -> Void)? {
        get { state.withLock { $0.onConfiguredPasswordRefused } }
        set { state.withLock { $0.onConfiguredPasswordRefused = newValue } }
    }
    /// Asks the UI for a username when the host has none configured.
    var usernamePrompt: (@Sendable (String) -> String?)? {
        get { state.withLock { $0.usernamePrompt } }
        set { state.withLock { $0.usernamePrompt = newValue } }
    }
    /// Asks the user whether to trust a host key seen for the first time
    /// (nothing pinned for the host in either known_hosts file). Called on
    /// the worker queue, synchronously, inside the key exchange — before
    /// anything is saved and before any credential is sent — exactly like
    /// `passwordPrompt`. The second argument turns true once the session is
    /// stopped (tab closed, quit): the dialog must then go away and answer
    /// `.stopped`. nil = no way to ask = the key is refused (fail closed).
    var hostKeyPrompt: HostKeyPrompt? {
        get { state.withLock { $0.hostKeyPrompt } }
        set { state.withLock { $0.hostKeyPrompt = newValue } }
    }
    typealias HostKeyPrompt = @Sendable (HostKeyQuestion, _ isCancelled: @escaping @Sendable () -> Bool) -> HostKeyAnswer
    /// Reports the (username, password) that actually authenticated, so the
    /// app can remember it for reconnects.
    var onPasswordWorked: (@Sendable (String, String) -> Void)? {
        get { state.withLock { $0.onPasswordWorked } }
        set { state.withLock { $0.onPasswordWorked = newValue } }
    }
    /// The hop a question is about while `isAskingForJumpHost`.
    var jumpInQuestion: JumpHop? { state.withLock { $0.jumpInQuestion } }
    /// The hop whose login was refused in the run that just ended.
    var refusedJump: JumpHop? { state.withLock { $0.refusedJump } }

    var onJumpPasswordWorked: (@Sendable (JumpHop, String, String) -> Void)? {
        get { state.withLock { $0.onJumpPasswordWorked } }
        set { state.withLock { $0.onJumpPasswordWorked = newValue } }
    }
    /// Which host's key was refused in this run (`host:port`), or nil.
    var refusedHost: String? {
        get { state.withLock { $0.refusedHost } }
        set { state.withLock { $0.refusedHost = newValue } }
    }


    // The algorithm lists live in SheepSSH: `AlgorithmPreferences.modern`
    // (libssh 0.12's client default) and `.legacy` (modern first, then the
    // old algorithms, so new gear still negotiates the best it has while
    // 15-year-old switches connect).

    // MARK: Thread-safe surface

    func start(_ config: SSHConfig) {
        let accepted = state.withLock { state in
            // One session owns this worker queue at a time. In
            // particular, do not let start() race teardown after stop().
            guard !state.runActive else { return false }
            state.runActive = true
            state.running = true
            state.pendingWrites.removeAll()
            state.writeOverflowNotified = false
            state.pendingResize = nil
            return true
        }
        // A refusal must SAY so. Every caller today builds a fresh worker, so
        // this cannot fire; a future in-place reconnect that rejected here in
        // silence would leave the tab on "connecting…" with nothing to show.
        guard accepted else {
            closeSession("a session is still shutting down on this connection — try again")
            return
        }
        queue.async { [weak self] in
            self?.run(config)
        }
    }

    func stop() {
        state.withLock { state in
            state.running = false
            // Holding the Mutex prevents a race with teardown closing and
            // invalidating (or reusing) the descriptor.
            if state.wakeFD >= 0 {
                var byte: UInt8 = 0
                _ = Darwin.write(state.wakeFD, &byte, 1)
            }
        }
    }

    /// A login question is going up: what was typed before it was meant for the question, and the shell must not get it as a
    /// command after the login. A paste being paced hears of it.
    func dropPendingInput() {
        let discarded: (@Sendable () -> Void)? = state.withLock { state in
            guard !state.pendingWrites.isEmpty else { return nil }
            state.pendingWrites.removeAll()
            return state.onInputDiscarded
        }
        discarded?()
    }

    /// Input accepted and not yet handed to the channel: a ZMODEM send
    /// (`ZModemDriver`) feeds the line only while this is small.
    var pendingWriteBytes: Int { state.withLock { $0.pendingWrites.count } }

    /// Returns false when the input was refused, so a paced paste can stop
    /// instead of reporting lines it never sent.
    @discardableResult
    func write(_ bytes: [UInt8]) -> Bool {
        // Fired outside the lock: onNotice hops to the main actor, and this
        // Mutex is not recursive.
        var notice: (@Sendable (String) -> Void)?
        var message = ""
        var accepted = false
        var discarded: (@Sendable () -> Void)?
        state.withLock { state in
            // A dead session refuses the same way a wedged one does: the Bool
            // says so, and `onInputDiscarded` fires, so a paced paste stops
            // here instead of counting the line. SerialWorker already did.
            guard state.running else { discarded = state.onInputDiscarded; return }
            // All-or-nothing. The old code appended `bytes.prefix(room)`,
            // which on a wedged session sent the FRONT of a paste and threw
            // the rest away — half an escape sequence or half a config line
            // reaching the device is worse than nothing reaching it.
            guard state.pendingWrites.count + bytes.count <= Self.maxPendingWrites else {
                discarded = state.onInputDiscarded
                if !state.writeOverflowNotified {
                    state.writeOverflowNotified = true
                    notice = state.onNotice
                    // Two different failures wear one message otherwise, and
                    // the wrong one sends you debugging a healthy link.
                    message = bytes.count > Self.maxPendingWrites
                        ? "that paste is larger than SheepTerm will send in one go — nothing was sent"
                        : "connection is not draining — input is being discarded until it recovers"
                }
                return
            }
            state.writeOverflowNotified = false
            state.pendingWrites.append(contentsOf: bytes)
            accepted = true
            if state.wakeFD >= 0 {
                var byte: UInt8 = 0
                _ = Darwin.write(state.wakeFD, &byte, 1)
            }
        }
        if let notice { notice(message) }
        discarded?()
        return accepted
    }

    func resize(cols: Int, rows: Int) {
        state.withLock { state in
            guard state.running else { return }
            if let applied = state.appliedResize, applied.cols == cols, applied.rows == rows,
               state.pendingResize == nil {
                return
            }
            state.pendingResize = (cols, rows)
            if state.wakeFD >= 0 {
                var byte: UInt8 = 0
                _ = Darwin.write(state.wakeFD, &byte, 1)
            }
        }
    }

    /// The shell is up and a Files tab may ride this connection.
    var isInteractive: Bool { state.withLock { $0.running && $0.interactive } }

    /// A Files tab's way onto this session's connection (SFTP / SCP as a
    /// second channel — no second login). Nil unless the session is up.
    /// Opens nothing by itself: the engine asks for every channel.
    func openChannelBridge() -> SSHChannelBridge? {
        state.withLock { s in
            guard s.running, s.interactive, s.wakeFD >= 0 else { return nil }
            s.bridges.removeAll { $0.lost != nil }
            guard s.bridges.count < 4 else { return nil }
            let bridge = SSHChannelBridge(workerWake: s.wakeFD)
            s.bridges.append(bridge)
            return bridge
        }
    }

    /// False once `stop()` was called (tab closed, quit) or the session
    /// ended. The app's in-tab prompts poll it so a worker blocked on a
    /// question is freed even if no card ever answers (`PromptBridge`).
    var isRunning: Bool {
        state.withLock { $0.running }
    }

    /// Whether the question being asked right now belongs to the jump host
    /// (4.2 (9)): read by the prompt callbacks, which run on this worker's
    /// queue inside the handshake, so the card can say "via <bastion>".
    var isAskingForJumpHost: Bool {
        state.withLock { $0.askingForJumpHost }
    }

    /// Up to `limit` bytes from the front of the input queue. The rest stays
    /// queued — and counted against `maxPendingWrites` — so a stalled link
    /// fills the bounded queue (and the user is told) rather than the
    /// channel's buffer.
    private func takeWrites(limit: Int) -> [UInt8] {
        state.withLock { state in
            state.pendingWrites.take(limit)
        }
    }

    private func takeResize() -> (cols: Int, rows: Int)? {
        state.withLock { state in
            let resize = state.pendingResize
            state.pendingResize = nil
            return resize
        }
    }

    /// Every close message goes out through here.
    ///
    /// `hostKeyRefusedPrefix` must only ever START a message this worker
    /// wrote about a host key it refused: the controller keys on it to stop
    /// auto-reconnect and show the MITM warning. Round 2 moved the prefix to
    /// the front wherever it appeared, and most messages quote the server
    /// (its version line, DISCONNECT reason, open-failure text) — so a hostile
    /// server could forge the warning, with its own instructions. Refusals
    /// are now carried as a type (`HandshakeFailure.hostKey`,
    /// `hostKeyRefusal(in:)`), and anything else that happens to start with
    /// the prefix is defused.
    /// Every notice goes through here: most quote the server.
    private func notice(_ message: String) {
        onNotice?(Self.printable(message))
    }

    /// Server-controlled text (version line, DISCONNECT reason, algorithm
    /// names — all accepted in cleartext before the host key is checked)
    /// with its control characters made harmless before it reaches the
    /// terminal, as ONE line: an escape sequence there could rewrite the
    /// clipboard (OSC 52) or repaint a forged host-key warning over our
    /// prefix. The table — controls, DEL and bidi controls become U+FFFD,
    /// line breaks and tabs a space — is `LoginBanner.printable`, shared
    /// with the banner, which keeps its line breaks.
    static func printable(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map(LoginBanner.printable)))
    }

    private func closeSession(_ message: String, hostKeyRefusal: Bool = false, endedNormally: Bool = false) {
        // Sanitized first, then checked: the controller matches the prefix on
        // what it receives, so the check here must see the same text.
        let clean = Self.printable(message)
        if !hostKeyRefusal, clean.hasPrefix(Self.hostKeyRefusedPrefix)
            || !endedNormally && clean.hasPrefix(Self.sessionEndedPrefix) {
            onClosed?("server said: " + clean)
        } else {
            onClosed?(clean)
        }
    }

    /// The refusal text when `error` is (or wraps) a host key that changed
    /// during a rekey — a host-key decision, reported without any context
    /// prefix.
    static func hostKeyRefusal(in error: Error) -> String? {
        var underlying: Error = error
        if case .transport(let t)? = error as? UserAuthError { underlying = t }
        if case .transport(let t)? = error as? ConnectionError { underlying = t }
        if case .hostKeyChangedDuringRekey? = underlying as? SSHTransportError { return describe(underlying) }
        return nil
    }

    // MARK: Session lifecycle (everything below runs on `queue`)

    /// Why the handshake (TCP, key exchange, host key) did not produce a
    /// session. `.stopped` means the tab closed — nothing is reported.
    /// Internal, not private: TelnetWorker connects through `openTCP` too.
    nonisolated enum HandshakeFailure: Error {
        case stopped
        case negotiation(String)
        case message(String)
        /// A host key this worker refused; reported as is (it starts with
        /// `hostKeyRefusedPrefix`).
        case hostKey(String)
    }

    private func run(_ initialConfig: SSHConfig) {
        // Every return path — prompt cancellation, connection/authentication
        // failure, remote EOF, local stop, or I/O error — must make the public
        // surface reject further input and discard bytes belonging to the dead
        // session. This defer was registered first so the resource defers below
        // run before runActive is released for a possible later start().
        defer {
            state.withLock { state in
                state.running = false
                state.pendingWrites.removeAll(keepingCapacity: false)
                state.pendingResize = nil
                state.runActive = false
            }
        }
        var config = initialConfig
        refusedHost = nil
        refusedLogin = nil
        state.withLock { $0.refusedJump = nil; $0.routeMemo = JumpRouteMemo() }
        configuredRefusedThisRun = []
        // config.port is an unvalidated Int.
        guard (1...65535).contains(config.port) else {
            closeSession("invalid port \(config.port) — must be between 1 and 65535")
            return
        }

        // Self-pipe so write()/resize()/stop() wake whichever poll is waiting —
        // the handshake's as well as the interactive loop's. The write end is
        // non-blocking so a full pipe can never stall a caller.
        var pipeFDs: [Int32] = [0, 0]
        guard pipe(&pipeFDs) == 0 else {
            closeSession("pipe failed: \(String(cString: strerror(errno)))")
            return
        }
        let pipeRead = pipeFDs[0]
        let pipeWrite = pipeFDs[1]
        _ = fcntl(pipeWrite, F_SETFL, O_NONBLOCK)
        _ = fcntl(pipeRead, F_SETFL, O_NONBLOCK)
        // Never inherited by a local shell tab's child (see openTCP).
        _ = fcntl(pipeWrite, F_SETFD, FD_CLOEXEC)
        _ = fcntl(pipeRead, F_SETFD, FD_CLOEXEC)
        state.withLock { $0.wakeFD = pipeWrite }
        defer {
            state.withLock { $0.wakeFD = -1 }
            close(pipeRead)
            close(pipeWrite)
        }

        // Jump host: the bastion is connected, checked and logged into first,
        // and the real host's SSH then runs over a direct-tcpip channel of it.
        var tunnel: SSHLink.Tunnel?
        let steps = config.jumpSteps
        defer { routeUnderQuestion = nil }
        if !steps.isEmpty {
            guard let made = establishRoute(steps[...], toHost: config.host, port: config.port, wake: pipeRead) else { return }
            tunnel = made
        }
        routeUnderQuestion = tunnel.map { ($0, pipeRead) }

        var usedLegacy = config.mode == .legacy
        let link: SSHLink
        switch connectAndExchangeKeys(config, legacy: usedLegacy, wake: pipeRead, via: tunnel,
                                      keepingRoute: config.mode == .auto) {
        case .success(let established):
            link = established
        case .failure(.negotiation(let why)) where config.mode == .auto:
            notice("modern negotiation failed (\(why)) — retrying with legacy algorithms…")
            usedLegacy = true
            // A failed negotiation took the bastion channel with it (the far
            // end hung up on the channel) and nothing else: the hops under it
            // are still up and logged in, so the retry gets a fresh channel
            // on the same bastion. Building the route again logged into every
            // hop again — a one-time code or a Connect Once key asked twice.
            if let old = tunnel {
                guard let made = reopenTunnel(old, toHost: config.host, port: config.port, wake: pipeRead) else { return }
                tunnel = made
                routeUnderQuestion = (made, pipeRead)
            }
            switch connectAndExchangeKeys(config, legacy: true, wake: pipeRead, via: tunnel) {
            case .success(let established):
                link = established
            case .failure(let failure):
                report(failure)
                return
            }
        case .failure(let failure):
            report(failure)
            return
        }
        defer { link.shutdown() }

        // The username is asked HERE, after the key exchange and the host-key
        // decision (4.2 (9)) — the order the in-tab card shows: connect →
        // host key → username → password. Nothing before userauth needs it.
        // The server's LoginGraceTime runs while the user types, as it does
        // for the password.
        if config.username.trimmingCharacters(in: .whitespaces).isEmpty {
            let ask = usernamePrompt, question = "Username for \(config.host)"
            guard let user = keepingRouteAlive({ ask?(question) })?
                .trimmingCharacters(in: .whitespaces), !user.isEmpty else {
                if isRunning { closeSession("connection cancelled — no username given") }
                return
            }
            config.username = user
            onUsernameResolved?(user)
        }

        authCancelled = false
        authTransportError = nil
        guard authenticate(link, config, side: .target, legacy: usedLegacy, wake: pipeRead) else {
            // Only a live session reports failure — a tab closed mid-auth
            // must not print a fake "authentication failed". A prompt the
            // user dismissed is reported as a cancellation: the controller
            // turns that into a status auto-reconnect leaves alone.
            if isRunning {
                // A link that died during the handshake is NOT a credential
                // problem, and saying it was did real damage: the prompt came
                // up on a socket that was already gone, the dismissal was
                // recorded as "cancelled", and "cancelled" is exactly the
                // status auto-reconnect refuses to act on. The one moment a
                // drop is most likely to be misread was also the one moment
                // recovery was switched off.
                if let refusal = hostKeyRefusedDuringAuth {
                    closeSession(refusal, hostKeyRefusal: true)
                } else if let transport = authTransportError {
                    // A configured password already refused stays refused.
                    if configuredRefusedThisRun.contains(.target) { refusedLogin = .target }
                    closeSession(transport)
                } else {
                    if !authCancelled { refusedLogin = .target }
                    closeSession(authCancelled ? "connection cancelled — no password given" : "authentication failed")
                }
            }
            return
        }
        onLoggedIn?()

        let connection = SSHConnection(transport: link.transport)
        // Messages that arrived with (or right after) USERAUTH_SUCCESS belong
        // to the connection layer now.
        link.route = { try connection.handle($0) }
        do {
            try link.drainMessages()
        } catch {
            closeSession("connection lost: \(Self.describe(error))")
            return
        }

        let channel: UInt32
        do {
            channel = try connection.openSession()
        } catch {
            closeSession("channel open failed: \(Self.describe(error))")
            return
        }
        var pending: [SSHConnection.Event] = []
        switch waitFor(link, connection, wake: pipeRead, collecting: &pending, until: { events in
            events.contains { event in
                switch event {
                case .channelOpened(channel), .channelOpenFailed(channel, _, _): return true
                default: return false
                }
            }
        }) {
        case .failure(let failure):
            report(failure, prefix: "channel open failed: ")
            return
        case .success:
            for event in pending {
                if case .channelOpenFailed(channel, _, let description) = event {
                    closeSession("channel open failed: \(description.isEmpty ? "refused by the server" : description)")
                    return
                }
            }
        }

        // pty first. Only record a size the server actually took. `resize`
        // skips a request that matches the last APPLIED size, so claiming this
        // one regardless meant a refused pty-size swallowed the first real
        // resize to the same dimensions — and the far end never learned how
        // big the window was.
        guard let ptyGranted = requestAndWait("pty-req", link, connection, channel, wake: pipeRead, collecting: &pending, send: {
            try connection.requestPTY(channel, columns: config.initialCols, rows: config.initialRows)
        }) else { return }
        if ptyGranted {
            state.withLock { $0.appliedResize = (config.initialCols, config.initialRows) }
        }

        // Agent forwarding: the far end asks for our keys by opening an
        // "auth-agent@openssh.com" channel per request; the connection layer
        // only accepts those after auth-agent-req.
        var forwarder: AgentForwarder?
        if config.agentForward {
            if let path = SSHAgent.socketPath {
                // No reply is asked for (as OpenSSH and libssh): a device that
                // never answers must not stall the shell. A refusal simply
                // means no agent channel ever opens.
                do {
                    try connection.requestAgentForwarding(channel)
                    forwarder = AgentForwarder(socketPath: path)
                } catch {
                    closeSession("auth-agent-req failed: \(Self.describe(error))")
                    return
                }
            } else {
                notice("agent forwarding: SSH_AUTH_SOCK is not set — no ssh-agent to forward")
            }
        }
        defer { forwarder?.closeAll() }

        guard let shellGranted = requestAndWait("shell", link, connection, channel, wake: pipeRead, collecting: &pending, send: {
            try connection.requestShell(channel)
        }) else { return }
        guard shellGranted else {
            closeSession("shell request failed: the server refused to start a shell")
            return
        }

        // Port forwards: listeners on 127.0.0.1 only, bound once the shell is
        // up (a refused login must not have opened ports). A port that will
        // not bind is said in the tab; the others still start.
        // Remote forwards (-R) are asked of the server here too; its answers
        // arrive in the I/O loop and are said there.
        var portForwarder: PortForwarder?
        if !config.forwards.isEmpty {
            let forwarder = PortForwarder(rules: config.forwards)
            let started = forwarder.start()
            for message in forwarder.takeNotices() { notice(message) }
            if !started.isEmpty {
                notice("forwarding " + started.map(\.label).joined(separator: ", ") + " (127.0.0.1)")
            }
            let asked = (try? forwarder.requestRemote(connection: connection)) ?? []
            if !started.isEmpty || !asked.isEmpty { portForwarder = forwarder }
        }
        defer { portForwarder?.closeAll() }

        // Only now is the session actually usable — reporting "Connected"
        // before the shell is granted would lie on VTY-full devices.
        let negotiated = link.transport.negotiated
        let kex = negotiated?.kex.rawValue ?? "?"
        let cipher = negotiated?.cipherClientToServer.rawValue ?? "?"
        var status = "ssh2 · \(cipher) · \(kex) · \(config.host):\(config.port) · \(config.username)"
        if !steps.isEmpty { status += " · via " + steps.map(\.hop.label).joined(separator: " → ") }
        if usedLegacy { status += " · LEGACY" }
        if forwarder != nil { status += " · agent" }
        // Local listeners now, plus every -R asked (the server's answer is a notice).
        if let portForwarder {
            status += " · fwd \(portForwarder.listening.count + portForwarder.rules.filter(\.isRemote).count)"
        }
        // From "Connected" on a Files tab may ride this connection; its
        // commands wait for the I/O loop (and hear the end if it never runs).
        state.withLock { $0.interactive = true }
        onStatus?(status)

        // Output that arrived while the pty/shell replies were awaited (a
        // device that prints its prompt before answering) is not lost.
        var endedDuringSetup = false
        for event in pending {
            deliver(event, channel: channel, forwarder: forwarder, ports: portForwarder, connection: connection)
            // A VTY-full device can grant the shell, print "All lines busy"
            // and close in the same read: that is a normal end, not a drop.
            switch event {
            case .eof(channel), .closed(channel): endedDuringSetup = true
            default: break
            }
        }

        // Live from here: a network change the socket itself cannot see is
        // reported by the path watcher, not by the keepalive clocks inside
        // ioLoop (they own every slower death). See SessionPathWatcher.
        let pathWatcher = SessionPathWatcher()
        pathWatcher.start(local: SessionPathWatcher.localAddress(of: link.fd), wake: pipeWrite)
        // stop() must run BEFORE the self-pipe's write end is closed by the
        // defer registered earlier — a late handler writing a reused fd is a
        // poke at someone else's descriptor. LIFO gives exactly that.
        defer { pathWatcher.stop() }

        let failure = endedDuringSetup ? nil
            : ioLoop(link: link, connection: connection, channel: channel, pipeRead: pipeRead,
                     forwarder: forwarder, ports: portForwarder, watcher: pathWatcher)
        // Files tabs riding this connection hear it is over — before the
        // self-pipe they poke is closed (an earlier defer).
        let bridges = state.withLock { s -> [SSHChannelBridge] in
            s.interactive = false
            defer { s.bridges.removeAll() }
            return s.bridges
        }
        for bridge in bridges { bridge.end("the terminal session ended") }

        if connection.isOpen(channel) {
            try? connection.sendEOF(channel)
            try? connection.close(channel)
        }
        if let failure {
            closeSession(failure.message, hostKeyRefusal: failure.hostKeyRefusal)
        } else {
            // `exit`, logout, or the device closing the session itself (an
            // idle exec-timeout): an end, not a drop — auto-reconnect must
            // leave it alone (the owner's call; libssh-era builds logged
            // straight back in).
            closeSession(Self.sessionEndedPrefix + "\(config.host) closed.", endedNormally: true)
        }
    }

    /// The jump half of `run`: connect to the bastion, verify its host key,
    /// authenticate, and open a direct-tcpip channel to the real host. Every
    /// failure is reported here with the bastion named, and nil comes back.
    /// The bastion link is owned by the returned tunnel; the inner link
    /// closes it with itself.
    ///
    /// `steps` = this hop (the last) and the hops before it: the hop is
    /// reached through a tunnel of THOSE (6.1 (34)), built here by the same
    /// function. A legacy retry of the hop reopens only the channel under it
    /// (`reopenTunnel`): a failed negotiation takes that channel along and
    /// nothing below it.
    private func establishRoute(_ steps: ArraySlice<JumpStep>, toHost nextHost: String, port nextPort: Int, wake: Int32) -> SSHLink.Tunnel? {
        guard let step = steps.last else { return nil }
        let earlier = steps.dropLast()
        let hop = step.hop
        let depth = steps.count
        // What an earlier build of this hop in the same run was told.
        var hopConfig = state.withLock { $0.routeMemo }.applied(to: hop.asConfig(), for: hop, depth: depth)
        hopConfig.identity = step.identity
        hopConfig.identityName = step.identityName
        hopConfig.authMethod = step.authMethod
        guard (1...65535).contains(hopConfig.port) else {
            closeSession("jump host \(hop.host): invalid port \(hopConfig.port)")
            return nil
        }
        /// The wire to this hop: nil = straight there. `.failure` = an
        /// earlier hop failed (it has reported itself).
        func wire() -> Result<SSHLink.Tunnel?, HandshakeFailure> {
            guard !earlier.isEmpty else { return .success(nil) }
            guard let made = establishRoute(earlier, toHost: hop.host, port: hop.port, wake: wake) else { return .failure(.stopped) }
            return .success(made)
        }
        guard case .success(let under) = wire() else { return nil }
        routeUnderQuestion = under.map { ($0, wake) }
        // After the hops before it: their questions were theirs.
        state.withLock { $0.askingForJumpHost = true; $0.jumpInQuestion = hop }
        defer { state.withLock { $0.askingForJumpHost = false; $0.jumpInQuestion = nil } }
        notice("via jump host \(hop.label) — connecting…")
        let prefix = "jump host \(hop.label): "
        var usedLegacy = hopConfig.mode == .legacy || (hopConfig.mode == .auto && state.withLock { $0.routeMemo[hop, depth: depth].legacy })
        let link: SSHLink
        switch connectAndExchangeKeys(hopConfig, legacy: usedLegacy, wake: wake, via: under,
                                      keepingRoute: hopConfig.mode == .auto && !usedLegacy) {
        case .success(let established):
            link = established
        case .failure(.negotiation(let why)) where hopConfig.mode == .auto && !usedLegacy:
            notice("jump host \(hop.label): modern negotiation failed (\(why)) — retrying with legacy algorithms…")
            usedLegacy = true
            state.withLock { $0.routeMemo[hop, depth: depth].legacy = true }
            // As for the target (see `run`): the hops before this one stay
            // logged in; only the channel to this hop is opened again.
            var again: SSHLink.Tunnel?
            if let under {
                guard let made = reopenTunnel(under, toHost: hop.host, port: hop.port, wake: wake) else { return nil }
                again = made
                routeUnderQuestion = (made, wake)
            }
            switch connectAndExchangeKeys(hopConfig, legacy: true, wake: wake, via: again) {
            case .success(let established): link = established
            case .failure(let failure): report(failure, prefix: prefix); return nil
            }
        case .failure(let failure):
            report(failure, prefix: prefix)
            return nil
        }
        // The bastion's username, after its host key — as for the target.
        if hopConfig.username.trimmingCharacters(in: .whitespaces).isEmpty {
            let ask = usernamePrompt, question = "Username for jump host \(hop.host)"
            guard let user = keepingRouteAlive({ ask?(question) })?
                .trimmingCharacters(in: .whitespaces), !user.isEmpty else {
                if isRunning { closeSession("connection cancelled — no username given for jump host \(hop.host)") }
                link.close()
                return nil
            }
            hopConfig.username = user
            state.withLock { $0.routeMemo[hop, depth: depth].username = user }
        }
        authCancelled = false
        authTransportError = nil
        // `authenticate` reports an accepted password through
        // `onPasswordWorked`, which the controller files under ITS host — the
        // target. For the hop it must go through the jump door instead, or
        // the bastion's user and password would be remembered for the target
        // (and handed to it on a later connect).
        let targetDoor = onPasswordWorked
        onPasswordWorked = { [weak self] user, password in
            self?.state.withLock { $0.routeMemo[hop, depth: depth].username = user; $0.routeMemo[hop, depth: depth].password = password }
            self?.onJumpPasswordWorked?(hop, user, password)
        }
        defer { onPasswordWorked = targetDoor }
        // A refusal of THIS hop's saved password, not an earlier hop's.
        let refusedBefore = configuredRefusedThisRun.filter { $0 == .jumpHost }.count
        guard authenticate(link, hopConfig, side: .jumpHost, legacy: usedLegacy, wake: wake,
                           bannerHeading: "jump host \(hop.label) — login banner:") else {
            if isRunning {
                if let refusal = hostKeyRefusedDuringAuth {
                    closeSession(refusal, hostKeyRefusal: true)
                } else if let transport = authTransportError {
                    if configuredRefusedThisRun.filter({ $0 == .jumpHost }).count > refusedBefore { refusedLogin = .jumpHost; state.withLock { $0.refusedJump = hop } }
                    closeSession(prefix + transport)
                } else if authCancelled {
                    // "connection cancelled" FIRST, never behind the prefix:
                    // the controller and `ConnectionCardPlan.offersTryAgain`
                    // key the user's own Cancel on that prefix (no red
                    // failure, no Try Again, no auto-reconnect re-asking).
                    closeSession("connection cancelled — no password given for jump host \(hop.host)")
                } else {
                    refusedLogin = .jumpHost
                    state.withLock { $0.refusedJump = hop }
                    closeSession(prefix + "authentication failed")
                }
            }
            link.close()
            return nil
        }
        let connection = SSHConnection(transport: link.transport)
        link.route = { try connection.handle($0) }
        do {
            try link.drainMessages()
        } catch {
            closeSession(prefix + "connection lost: \(Self.describe(error))")
            link.close()
            return nil
        }
        return openTunnel(on: link, connection: connection, label: hop.label, toHost: nextHost, port: nextPort, wake: wake)
    }

    /// A fresh direct-tcpip channel on the bastion of `old`, for a legacy
    /// retry of the host behind it. The old channel is already closed
    /// (`SSHLink.closeKeepingRoute`); whatever the far end still sends on it
    /// is dropped by the tunnel's read like any other channel's.
    private func reopenTunnel(_ old: SSHLink.Tunnel, toHost nextHost: String, port nextPort: Int, wake: Int32) -> SSHLink.Tunnel? {
        openTunnel(on: old.bastion, connection: old.adapter.connection, label: old.label,
                   toHost: nextHost, port: nextPort, wake: wake)
    }

    /// Asks the logged-in bastion `link` for a direct-tcpip channel to
    /// `nextHost:nextPort` and wraps it as the wire for the next transport.
    /// A failure is reported with the bastion named, closes the bastion (and
    /// everything under it) and returns nil.
    private func openTunnel(on link: SSHLink, connection: SSHConnection, label: String,
                            toHost nextHost: String, port nextPort: Int, wake: Int32) -> SSHLink.Tunnel? {
        let prefix = "jump host \(label): "
        let channel: UInt32
        do {
            channel = try ChannelTunnel.open(on: connection, host: nextHost, port: nextPort)
        } catch {
            closeSession(prefix + "could not ask for a tunnel: \(Self.describe(error))")
            link.close()
            return nil
        }
        var pending: [SSHConnection.Event] = []
        switch waitFor(link, connection, wake: wake, collecting: &pending, until: { events in
            ChannelTunnel.outcome(of: events, channel: channel) != nil
        }) {
        case .failure(let failure):
            report(failure, prefix: prefix + "tunnel: ")
            link.close()
            return nil
        case .success:
            let target = "\(nextHost):\(nextPort)"
            if let outcome = ChannelTunnel.outcome(of: pending, channel: channel),
               let why = ChannelTunnel.explain(outcome, target: target) {
                closeSession(prefix + why)
                link.close()
                return nil
            }
        }
        notice("tunnel to \(nextHost):\(nextPort) open through \(label)")
        let adapter = ChannelTunnel(connection: connection, channel: channel)
        // The target's first bytes (its version line) routinely arrive in
        // the same read as OPEN_CONFIRMATION; `waitFor` collected them into
        // `pending`, and they are the inner transport's to read (the next
        // `step` feeds them: `SSHLink.hasBufferedInbound`).
        adapter.absorb(pending)
        return SSHLink.Tunnel(bastion: link, adapter: adapter, label: label)
    }

    private func report(_ failure: HandshakeFailure, prefix: String = "") {
        guard isRunning else { return }
        switch failure {
        case .stopped: return
        case .negotiation(let why): closeSession(prefix + why)
        case .message(let message): closeSession(prefix + message)
        case .hostKey(let refusal): closeSession(refusal, hostKeyRefusal: true)
        }
    }

#if SHEEPTERM_TESTING
    /// Passes of the interactive loop (= its poll returns): the idle-wake
    /// count the worker harness checks.
    let _testLoopPasses = Atomic<Int>(0)
    /// The most far-host bytes parked in the tunnel during a held question.
    let _testMostParkedDuringQuestion = Mutex<Int>(0)

    /// Compiled only by the standalone worker regression harness.
    func _testLifecycleSnapshot() -> (
        running: Bool,
        runActive: Bool,
        pendingWriteCount: Int,
        hasPendingResize: Bool
    ) {
        state.withLock {
            ($0.running, $0.runActive, $0.pendingWrites.count, $0.pendingResize != nil)
        }
    }
#endif

    // MARK: Connect + key exchange

    /// Holds a host-key refusal made inside the key exchange (the validator
    /// runs synchronously on this queue, but is a @Sendable closure).
    /// Set by authenticate() when a rekey during authentication presented a
    /// different host key. Worker-queue only.
    nonisolated(unsafe) private var hostKeyRefusedDuringAuth: String?

    /// The hops under the link a question to the user is about (6.1 (62)),
    /// with the worker's wake pipe: nil = straight there. Set where each link
    /// of a route starts its handshake; worker-queue only.
    nonisolated(unsafe) private var routeUnderQuestion: (tunnel: SSHLink.Tunnel, wake: Int32)?

    /// One question to the user (`ask` blocks until the card is answered or
    /// the session stops) while the hops under the link it is about stay
    /// served: their keepalives and channel requests answered, window
    /// updates taken, the next host's bytes parked in its channel for later
    /// (`SSHLink.hasBufferedInbound`). Left unread, a bastion with
    /// ClientAliveInterval hung up while the user typed, and the answer went
    /// into a dead tunnel. `ask` runs on another thread; the link waiting for
    /// the answer is never touched, and what `ask` returns is returned as is.
    /// A stopped worker is freed exactly as before: `ask` sees the stop and
    /// returns. A hop that fails here stops being served — the link that
    /// rides it finds out on its next step, as without this.
    ///
    /// Bounded (6.1 (62) review): the tunnel's window is automatic, so while
    /// the card is up nothing held the far host back — a broken or hostile
    /// one could park bytes here at link speed. Once `maximumParkedDuringQuestion`
    /// are parked the route is no longer read until the answer: TCP flow
    /// control holds the far end again, as before 6.1 (62), and past that
    /// point the bastion's keepalives go unanswered as they did then.
    private func keepingRouteAlive<T: Sendable>(_ ask: @escaping @Sendable () -> T) -> T {
        guard let route = routeUnderQuestion else { return ask() }
        let answer = Mutex<T?>(nil)
        let answered = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let value = ask()
            answer.withLock { $0 = value }
            // Wakes the poll below at once. Written BEFORE the signal: run()
            // cannot have closed the pipe until this wait is over.
            self.state.withLock { state in
                if state.wakeFD >= 0 {
                    var byte: UInt8 = 0
                    _ = Darwin.write(state.wakeFD, &byte, 1)
                }
            }
            answered.signal()
        }
        var serving = true
        while answered.wait(timeout: .now()) == .timedOut {
            guard serving else { answered.wait(); break }
            let parked = route.tunnel.adapter.inboundCount
#if SHEEPTERM_TESTING
            _testMostParkedDuringQuestion.withLock { $0 = max($0, parked) }
#endif
            guard parked < Self.maximumParkedDuringQuestion else {
                // Full: leave the socket unread until the answer (the poll
                // below would only spin on bytes we will not take).
                answered.wait()
                break
            }
            do {
                try route.tunnel.bastion.step(timeoutMS: 200, wake: route.wake, extra: [])
                // The bastion's other channels' events are dropped, as by
                // the tunnel's own read.
                _ = route.tunnel.adapter.absorb(route.tunnel.adapter.connection.takeEvents())
            } catch {
                serving = false
            }
        }
#if SHEEPTERM_TESTING
        _testMostParkedDuringQuestion.withLock { $0 = max($0, route.tunnel.adapter.inboundCount) }
#endif
        return answer.withLock { $0 }!
    }

    /// The far host's bytes parked in the tunnel while a question is up,
    /// past which the route is left unread until the answer: one step reads
    /// at most `SSHLink.maxReadsPerStep` buffers more.
    static let maximumParkedDuringQuestion = 1 << 20

    /// A lookup's result, handed between the resolver thread and the worker.
    /// The list travels as a bit pattern: an Int is Sendable, a pointer is not.
    nonisolated private final class ResolutionBox: Sendable {
        nonisolated struct Outcome: Sendable { var done = false, abandoned = false, rc: Int32 = 0, list = 0 }
        let outcome = Mutex(Outcome())
        let finished = DispatchSemaphore(value: 0)
    }

    nonisolated private enum AuthStep { case success, partial, exhausted, stop }

    /// A keyboard-interactive prompt's own words: letters only, and only
    /// what follows "user@host's " when the device embeds that (a host or
    /// user name must not read as "new" or "again").
    static func promptWords(_ normalized: String) -> Set<String> {
        Set(ownText(normalized).split { !$0.isLetter }.map(String.init))
    }

    private static func ownText(_ normalized: String) -> Substring {
        var text = Substring(normalized)
        if let range = text.range(of: "'s ", options: .backwards) { text = text[range.upperBound...] }
        return text
    }

    /// What a keyboard-interactive prompt asks for, from its own words (a
    /// host named encoder-03 or newyork-core must not read as "code"/"new").
    /// `newPassword`: a password change ("New password:", "Retype new
    /// password:", "Verify password:", "Re-enter password:") — the word
    /// password is required, so a SecurID "new PIN" / "new passcode" is not
    /// taken for one (and never saved as the password).
    static func classifyPrompt(_ normalized: String) -> (additionalFactor: Bool, newPassword: Bool) {
        let words = promptWords(normalized)
        let text = ownText(normalized)
        let additional = !words.isDisjoint(with: ["otp", "token", "tokencode", "verification", "code", "passcode", "pin"])
        let mentionsPassword = words.contains("password") || text.contains("newpassword")
        let changeWords = !words.isDisjoint(with: ["new", "retype", "reenter", "again", "confirm", "verify"])
            || text.contains("re-enter") || text.contains("newpassword")
        return (additional, mentionsPassword && changeWords && !additional)
    }

    nonisolated private final class RefusalBox: Sendable {
        /// Why the validator said no: `.hostKey` (a refusal), `.message` (the
        /// user declined a first-seen key) or `.stopped` (the tab closed
        /// while the question was open).
        let reason = Mutex<HandshakeFailure?>(nil)
        /// Time the validator spent waiting for the user to answer the
        /// first-connection question. The connect budget is for the network:
        /// a person reading a fingerprint must not run it out.
        let waitedForUser = Mutex<Duration>(.zero)
    }

    nonisolated private final class KnownHostsSnapshot: Sendable {
        let files: Mutex<KnownHostsFiles?>
        init(_ files: KnownHostsFiles) { self.files = Mutex(files) }
    }

#if SHEEPTERM_TESTING
    /// Shortened by the worker harness so "the dialog does not eat the
    /// budget" is checked in seconds, not in 15.
    nonisolated(unsafe) static var connectBudget: Duration = .seconds(15)
#else
    static let connectBudget: Duration = .seconds(15)
#endif

    /// TCP connect, version exchange, key exchange, host key check — within
    /// the same 15 s libssh's SSH_OPTIONS_TIMEOUT gave the whole connect.
    /// Time spent waiting on the first-connection trust question is NOT
    /// counted: the deadline moves out by exactly that long (the password
    /// prompt gets the same treatment by running before its own clock).
    /// `keepingRoute`: a negotiation failure over a tunnel closes only the
    /// channel and leaves the bastion up, for the caller's legacy retry
    /// (`reopenTunnel`); every other failure closes the route as before.
    private func connectAndExchangeKeys(_ config: SSHConfig, legacy: Bool, wake: Int32,
                                        via tunnel: SSHLink.Tunnel? = nil,
                                        keepingRoute: Bool = false) -> Result<SSHLink, HandshakeFailure> {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: Self.connectBudget)
        var fd: Int32 = -1
        if tunnel == nil {
            switch Self.openTCP(host: config.host, port: config.port, deadline: deadline, isRunning: { [weak self] in self?.isRunning ?? false }) {
            case .success(let socket): fd = socket
            case .failure(let failure): return .failure(failure)
            }
            Self.enableTCPKeepalive(on: fd)
        }

        let refusal = RefusalBox()
        let host = config.host, port = config.port
        // Offer the key types already pinned for this host first, as libssh
        // did: a device pinned as ECDSA or RSA that also has an ed25519 key
        // would otherwise present ed25519 and be refused as a type change.
        let base: AlgorithmPreferences = legacy ? .legacy : .modern
        let knownHosts = Self.loadKnownHosts()
        let snapshot = KnownHostsSnapshot(knownHosts)
        let transportConfig = SSHTransport.Configuration(
            preferences: base.preferringHostKeyTypes(knownHosts.pinnedKeyTypes(host: host, port: port)),
            softwareVersion: "SheepTerm",
            // Legacy also takes 1024-bit group-exchange primes: it already
            // offers diffie-hellman-group1-sha1, which is 1024-bit.
            groupExchangeBits: legacy ? 1024...8192 : 2048...8192,
            hostKeyValidator: { [weak self] key in
                guard let self else { return false }
                // Called once; the parsed files are not kept for the life
                // of the session (a managed Mac's system file can be large).
                let files = snapshot.files.withLock { f in defer { f = nil }; return f } ?? Self.loadKnownHosts()
                if let reason = self.verifyHostKey(key, host: host, port: port, files: files,
                                                   waited: { d in refusal.waitedForUser.withLock { $0 += d } }) {
                    refusal.reason.withLock { $0 = reason }
                    // Named here, where the host is known: a tunnelled session
                    // has two hosts and the Known Hosts offer must not blame
                    // the target for the bastion's key.
                    self.refusedHost = port == 22 ? host : (host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)")
                    return false
                }
                return true
            })
        let link = tunnel.map { SSHLink(tunnel: $0, transport: SSHTransport(configuration: transportConfig)) }
            ?? SSHLink(fd: fd, transport: SSHTransport(configuration: transportConfig))
        link.transport.start()
        let outcome = pump(link, wake: wake, deadline: deadline,
                           slack: { refusal.waitedForUser.withLock { $0 } }) { link.isReady }
        switch outcome {
        case .success:
            return .success(link)
        case .failure(var failure):
            if case .message(let text) = failure, text == Self.hostKeyRejectedMarker,
               let reason = refusal.reason.withLock({ $0 }) {
                failure = reason
            }
            if keepingRoute, case .negotiation = failure {
                link.closeKeepingRoute()
            } else {
                link.close()
            }
            return .failure(failure)
        }
    }

    static let hostKeyRejectedMarker = "\u{0}host-key-rejected"

    /// Pumps the link until `done()`, the deadline, a stop, or a failure.
    /// `slack`: how far the deadline has moved out (time spent waiting on
    /// the user inside the handshake), read on every pass.
    private func pump(_ link: SSHLink, wake: Int32, deadline: ContinuousClock.Instant?,
                      slack: () -> Duration = { .zero },
                      until done: () -> Bool) -> Result<Void, HandshakeFailure> {
        let clock = ContinuousClock()
        while true {
            if done() { return .success(()) }
            guard isRunning else { return .failure(.stopped) }
            if let deadline, clock.now >= deadline.advanced(by: slack()) {
                return .failure(.message(link.transport.isDiscardingCorruptPacket
                    ? "corrupted packet from the server (impossible length) — connection dropped"
                    : "timed out waiting for the server"))
            }
            do {
                try link.step(timeoutMS: 200, wake: wake, extra: [])
            } catch {
                return .failure(Self.handshakeFailure(error))
            }
        }
    }

    private static func handshakeFailure(_ error: Error) -> HandshakeFailure {
        if let refusal = hostKeyRefusal(in: error) { return .hostKey(refusal) }
        if let transport = error as? SSHTransportError {
            switch transport {
            case .negotiation: return .negotiation(describe(transport))
            // A group-exchange prime below modern's 2048 bits is what legacy
            // (1024…8192) exists to accept. A prime over 8192 bits or a bad
            // generator fails the same way under legacy, so no retry.
            case .keyExchange(.groupTooSmall): return .negotiation(describe(transport))
            case .hostKeyRejected: return .message(hostKeyRejectedMarker)
            // Some old devices do not send a KEXINIT we could fail to match:
            // they read ours and hang up with DISCONNECT ("no matching key
            // exchange method", reason 3). libssh's error text carried "kex"
            // and auto mode fell back to legacy; it must still.
            case .disconnectedByServer(let reason, let description):
                let text = description.lowercased()
                if reason == 3 || ["no match", "key exchange", "kex", "algorithm", "cipher"].contains(where: text.contains) {
                    return .negotiation(describe(transport))
                }
            default: break
            }
        }
        return .message(describe(error))
    }

    /// Human-readable text for anything SheepSSH or the socket can throw.
    static func describe(_ error: Error) -> String {
        switch error {
        case let e as SSHTransportError:
            switch e {
            case .versionExchange(let why): return why
            case .protocolError(let why): return "protocol error: \(why)"
            case .negotiation(.noCommonAlgorithm(let category, let offers)):
                return "no matching \(category) algorithm — the device offers: \(offers.joined(separator: ", "))"
            case .keyExchange(let why): return "key exchange failed: \(why)"
            case .signature(let why): return "the server's host-key signature did not verify (\(why))"
            case .packet(.macMismatch): return "corrupted packet (MAC mismatch)"
            case .packet(let why): return "bad packet: \(why)"
            case .hostKeyRejected: return "host key rejected"
            case .hostKeyChangedDuringRekey:
                return hostKeyRefusedPrefix + "⚠️ the server presented a different host key during rekey"
            case .disconnectedByServer(_, let description):
                return description.isEmpty ? "disconnected by the server" : "disconnected by the server: \(description)"
            case .closed: return "connection closed"
            }
        case let e as SSHLink.Failure:
            switch e {
            case .closedByPeer: return "connection closed by the server"
            case .socket(let why): return why
            }
        case let e as UserAuthError:
            switch e {
            case .transport(let t): return describe(t)
            case .protocolError(let why): return "protocol error: \(why)"
            default: return "\(e)"
            }
        case let e as ConnectionError:
            switch e {
            case .transport(let t): return describe(t)
            case .protocolError(let why): return "protocol error: \(why)"
            case .unknownChannel: return "protocol error: \(e)"
            }
        default:
            return "\(error)"
        }
    }

    /// Resolves and connects (every address getaddrinfo returns, in order)
    /// with a non-blocking connect bounded by `deadline`.
    /// getaddrinfo on its own thread: it blocks with no timeout of its own
    /// (an unreachable DNS server held the tab on "connecting…" for the
    /// resolver's full timeout, past the 15 s budget, and Stop could not
    /// interrupt it). The worker waits for it within the deadline; an
    /// abandoned lookup frees its own result when it finally returns.
    private static func resolve(host: String, port: Int, deadline: ContinuousClock.Instant,
                                isRunning: () -> Bool) -> Result<UnsafeMutablePointer<addrinfo>, HandshakeFailure> {
        let service = String(port)
        // No AI_NUMERICHOST shortcut for address literals: on an IPv6-only
        // network with NAT64, macOS's full getaddrinfo is what synthesizes
        // the IPv6 address for an IPv4 literal.
        let box = ResolutionBox()
        Thread.detachNewThread {
            var hints = addrinfo()
            hints.ai_family = AF_UNSPEC
            hints.ai_socktype = SOCK_STREAM
            hints.ai_protocol = IPPROTO_TCP
            var list: UnsafeMutablePointer<addrinfo>?
            let rc = getaddrinfo(host, service, &hints, &list)
            let keep = box.outcome.withLock { o -> Bool in
                guard !o.abandoned else { return false }
                o.done = true
                o.rc = rc
                o.list = Int(bitPattern: list)
                return true
            }
            if !keep, let list { freeaddrinfo(list) }
            box.finished.signal()
        }
        let clock = ContinuousClock()
        while true {
            let outcome = box.outcome.withLock { $0 }
            if outcome.done {
                guard outcome.rc == 0, let list = UnsafeMutablePointer<addrinfo>(bitPattern: outcome.list) else {
                    return .failure(.message("Failed to resolve hostname \(host) (\(String(cString: gai_strerror(outcome.rc))))"))
                }
                return .success(list)
            }
            let running = isRunning()
            if !running || clock.now >= deadline {
                // Abandon it — unless it finished this instant, then free it.
                let late = box.outcome.withLock { o -> Int in
                    o.abandoned = true
                    return o.done ? o.list : 0
                }
                if let list = UnsafeMutablePointer<addrinfo>(bitPattern: late) { freeaddrinfo(list) }
                return .failure(running ? .message("Timeout resolving \(host)") : .stopped)
            }
            // Woken the moment the lookup ends; the slices keep Stop and
            // the deadline checked.
            _ = box.finished.wait(timeout: .now() + .milliseconds(200))
        }
    }

    /// `openTCP` for the app's other SSH clients (the Files tab's
    /// `SFTPClient`): the same resolver, address walk and deadline, with the
    /// failure as plain text — nil = stopped (`isRunning` went false).
    nonisolated struct TCPOpenFailure: Error, Sendable { let message: String? }
    static func openTCPSocket(host: String, port: Int, deadline: ContinuousClock.Instant,
                              isRunning: () -> Bool) -> Result<Int32, TCPOpenFailure> {
        switch openTCP(host: host, port: port, deadline: deadline, isRunning: isRunning) {
        case .success(let fd): return .success(fd)
        case .failure(.message(let why)), .failure(.negotiation(let why)), .failure(.hostKey(let why)):
            return .failure(TCPOpenFailure(message: why))
        case .failure(.stopped): return .failure(TCPOpenFailure(message: nil))
        }
    }

    /// Shared with `TelnetWorker` — one connect path for every TCP session.
    static func openTCP(host: String, port: Int, deadline: ContinuousClock.Instant,
                                isRunning: () -> Bool) -> Result<Int32, HandshakeFailure> {
        let list: UnsafeMutablePointer<addrinfo>
        switch resolve(host: host, port: port, deadline: deadline, isRunning: isRunning) {
        case .success(let resolved): list = resolved
        case .failure(let failure): return .failure(failure)
        }
        let first = list
        defer { freeaddrinfo(list) }
        let clock = ContinuousClock()
        var lastError = "Connection refused"
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let info = cursor {
            cursor = info.pointee.ai_next
            let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            guard fd >= 0 else { continue }
            // Close-on-exec: a local shell tab forked later must not hold a
            // copy of this socket, or closing the tab sends no FIN and the
            // device's VTY stays taken ("All lines busy").
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            var on: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            // Disable Nagle: an interactive terminal wants keystrokes on the
            // wire immediately, not after a 40 ms buffering delay.
            _ = setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
            if Darwin.connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0 { return .success(fd) }
            guard errno == EINPROGRESS else {
                lastError = String(cString: strerror(errno))
                close(fd)
                continue
            }
            // With another address still to try, this one gets 5 s, not the
            // whole budget: a black-holed IPv6 (SYNs dropped, no RST) must
            // not use up the time the working IPv4 address needed.
            let isLast = cursor == nil
            let addressDeadline = isLast ? deadline : min(deadline, clock.now.advanced(by: .seconds(5)))
            while true {
                guard isRunning() else { close(fd); return .failure(.stopped) }
                let left = clock.now.duration(to: addressDeadline)
                if left <= .zero {
                    if !isLast, clock.now < deadline { lastError = "timed out"; break }
                    close(fd)
                    return .failure(.message("Timeout connecting to \(host)"))
                }
                var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let ms = Int32(min(200, max(1, left.components.seconds * 1000 + left.components.attoseconds / 1_000_000_000_000_000)))
                let ready = poll(&p, 1, ms)
                if ready < 0, errno != EINTR { lastError = String(cString: strerror(errno)); break }
                if ready <= 0 { continue }
                var error: Int32 = 0
                var length = socklen_t(MemoryLayout<Int32>.size)
                _ = getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length)
                if error == 0 { return .success(fd) }
                lastError = String(cString: strerror(error))
                break
            }
            close(fd)
        }
        return .failure(.message("Failed to connect: \(lastError)"))
    }

    // MARK: Host key

    static let hostKeyRefusedPrefix = "host key refused: "
    /// Starts the message of a session that ENDED (the shell exited or the
    /// device closed it) rather than dropped; only `closeSession(…,
    /// endedNormally: true)` may produce it.
    static let sessionEndedPrefix = "Connection to "

    /// ~/.ssh from the passwd entry, like libssh (and OpenSSH) — not $HOME.
    static var sshDirectory: String {
#if SHEEPTERM_TESTING
        if let dir = _testSSHDirectory { return dir }
#endif
#if DEBUG
        // Screenshot runs only (compiled out of Release): a scratch ~/.ssh.
        if let dir = ProcessInfo.processInfo.environment["SHEEPTERM_DEBUG_SSH_DIR"], !dir.isEmpty { return dir }
#endif
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            return String(cString: dir) + "/.ssh"
        }
        return NSHomeDirectory() + "/.ssh"
    }

    /// The system-wide file libssh (and OpenSSH) also consult. Read-only for
    /// us: a key found there is trusted, never copied to ~/.ssh.
    static let globalKnownHostsPath = "/etc/ssh/ssh_known_hosts"

    /// Both known_hosts files, parsed ONCE per connect: the pinned key types
    /// and the host-key check read the same snapshot.
    nonisolated struct KnownHostsFiles: Sendable {
        /// nil when ~/.ssh/known_hosts exists but cannot be read (fail closed).
        let user: KnownHosts?
        /// nil when missing or unreadable — the system file is not ours to
        /// fix, and OpenSSH ignores it then too.
        let global: KnownHosts?

        func pinnedKeyTypes(host: String, port: Int) -> [String] {
            var types = user?.pinnedKeyTypes(host: host, port: port) ?? []
            for type in global?.pinnedKeyTypes(host: host, port: port) ?? [] where !types.contains(type) {
                types.append(type)
            }
            return types
        }
    }

    static func loadKnownHosts(userPath: String = sshDirectory + "/known_hosts",
                               globalPath: String? = globalKnownHostsPath) -> KnownHostsFiles {
        func parse(_ path: String) -> KnownHosts? {
            guard let data = FileManager.default.contents(atPath: path) else { return nil }
            return KnownHosts(text: String(decoding: data, as: UTF8.self))
        }
        let user = FileManager.default.fileExists(atPath: userPath) ? parse(userPath) : KnownHosts(text: "")
        return KnownHostsFiles(user: user, global: globalPath.flatMap(parse))
    }

    nonisolated enum HostKeyVerdict: Equatable, Sendable {
        case trusted
        /// Not pinned anywhere: ask the user (`hostKeyPrompt`); only on
        /// "trust" is it saved to ~/.ssh (`trustOnFirstUse`).
        case firstSeen
        /// Starts with `hostKeyRefusedPrefix`.
        case refused(String)
    }

    /// The whole trust decision, as OpenSSH makes it over its two files: a
    /// match in EITHER file trusts the key, @revoked in either refuses it,
    /// and a pin found only in the system file is enforced (the user cannot
    /// clear it — an administrator must). Pure, so the rules are tested.
    static func hostKeyVerdict(user: KnownHosts.Result, global: KnownHosts.Result) -> HostKeyVerdict {
        // Every refusal starts with `hostKeyRefusedPrefix`: the controller
        // keys on it to give the tab a status auto-reconnect leaves alone. A
        // refused host key is a decision, not a link drop — retried, it
        // re-raised the MITM warning three times and spent the reconnect
        // budget on a device that would never be trusted that way.
        if case .revoked(let line) = user {
            return .refused(hostKeyRefusedPrefix + revokedStart + " on line \(line) of ~/.ssh/known_hosts — refusing it.")
        }
        if case .revoked(let line) = global {
            return .refused(hostKeyRefusedPrefix + revokedStart + " on line \(line) of \(globalKnownHostsPath) — refusing it.")
        }
        if case .ok = user { return .trusted }
        if case .ok = global { return .trusted }
        // Same type, different key (in either file) outranks a type change:
        // it is the stronger signal, and naming the user's type-change line
        // first would send them to delete a line that cannot clear it.
        switch (user, global) {
        case (.changed(let lines), _):
            return .refused(hostKeyRefusedPrefix + changedWarning + removalHint(lines: lines, reason: "reinstalled"))
        case (_, .changed(let lines)):
            return .refused(hostKeyRefusedPrefix + changedWarning + systemPinHint(lines: lines))
        case (.otherType(_, let lines), _):
            // A key of a type while we had another type recorded. A MITM that
            // offers only a key TYPE the victim has not pinned (the device is
            // pinned as ed25519; the attacker presents its own RSA key and
            // drops the ed25519 offer) lands exactly here. OpenSSH asks; we
            // refuse and say how to proceed (the first-use dialog is for a
            // host with NO pinned key — this host has one) —
            // the same shape as CHANGED, which is the same attack with the
            // same key type.
            return .refused(hostKeyRefusedPrefix + typeChangedWarning("~/.ssh/known_hosts")
                + removalHint(lines: lines, reason: "upgraded or reinstalled"))
        case (_, .otherType(_, let lines)):
            return .refused(hostKeyRefusedPrefix + typeChangedWarning(globalKnownHostsPath) + systemPinHint(lines: lines))
        default:
            return .firstSeen
        }
    }

    private static let changedWarning = "⚠️ HOST KEY CHANGED — possible man-in-the-middle. "
    private static let typeChangedStart = "⚠️ HOST KEY TYPE CHANGED"
    private static let revokedStart = "⚠️ this host key is marked @revoked"

    private static func typeChangedWarning(_ file: String) -> String {
        typeChangedStart + " — the server offers a key of a type that is not the one pinned in \(file) "
            + "(possible man-in-the-middle). "
    }

    /// A close message for a refusal that a known_hosts entry decided — the
    /// pinned key no longer matches (CHANGED / TYPE CHANGED) or the key is
    /// @revoked — so the tab can offer File → Known Hosts…. Not for an
    /// unreadable file, a first connection nobody could be asked about, or a
    /// key swapped during rekey (no known_hosts line explains those). Only
    /// `hostKeyVerdict` writes these starts, and `closeSession` defuses any
    /// server text that begins with `hostKeyRefusedPrefix`, so a hostile
    /// server cannot raise the offer.
    static func knownHostsConflict(_ closeMessage: String) -> KnownHostsConflict? {
        guard closeMessage.hasPrefix(hostKeyRefusedPrefix) else { return nil }
        let rest = closeMessage.dropFirst(hostKeyRefusedPrefix.count)
        if rest.hasPrefix(changedWarning) || rest.hasPrefix(typeChangedStart) { return .changed }
        if rest.hasPrefix(revokedStart) { return .revoked }
        return nil
    }

    nonisolated enum KnownHostsConflict: Sendable, Equatable {
        /// CHANGED or TYPE CHANGED: the pinned key is not the one offered.
        case changed
        /// The offered key is marked @revoked.
        case revoked
    }

    /// "line 5" / "lines 3, 9" over `sorted` (deduplicated, ascending).
    private static func lineList(sorted: [Int]) -> String? {
        guard !sorted.isEmpty else { return nil }
        return sorted.count == 1 ? "line \(sorted[0])" : "lines " + sorted.map(String.init).joined(separator: ", ")
    }

    private static func systemPinHint(lines: [Int]) -> String {
        let which = lineList(sorted: Array(Set(lines)).sorted()).map { " (\($0))" } ?? ""
        return "The pinned key is in the system-wide \(globalKnownHostsPath)\(which); if the device was reinstalled, "
            + "an administrator must update that file."
    }

    static let unreadableKnownHostsRefusal = hostKeyRefusedPrefix
        + "cannot read ~/.ssh/known_hosts — refusing to trust any host key. Fix or remove the file, then reconnect."

    /// What the first-connection trust question shows. Everything the user
    /// needs to compare against the device's own `show ssh server host-key`
    /// / `ssh-keygen -lf` output.
    nonisolated struct HostKeyQuestion: Sendable, Equatable {
        let host: String
        let port: Int
        /// "ssh-ed25519", "ssh-rsa", "ecdsa-sha2-nistp256", …
        let keyType: String
        /// OpenSSH's form: "SHA256:" + unpadded base64 of SHA-256(key blob).
        let fingerprint: String
        /// nil = first connection. Set = the user's known_hosts pins a
        /// different key for this host; the card offers "Trust This Key
        /// Too" (pinned BESIDE the old one — an HA pair's second box).
        var conflict: HostKeyConflict? = nil

        /// "host" on port 22, "host:port" otherwise ("[v6]:port" for an
        /// IPv6 literal, so the port cannot read as part of the address).
        var target: String {
            if port == 22 { return host }
            return host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
        }
    }

    /// What a key that does not match the pin is (`addableConflict`).
    nonisolated enum HostKeyConflict: Sendable, Equatable {
        /// Same type, different key.
        case changed
        /// Only keys of other types are pinned.
        case typeChanged
    }

    /// A refusal the user may override by pinning this key BESIDE the old
    /// one: only a conflict in the user's OWN file (CHANGED / TYPE CHANGED).
    /// Never @revoked, never a pin in the system file (an administrator's),
    /// never an unreadable file — those stay plain refusals.
    static func addableConflict(user: KnownHosts.Result, global: KnownHosts.Result) -> HostKeyConflict? {
        guard case .notFound = global else { return nil }
        switch user {
        case .changed: return .changed
        case .otherType: return .typeChanged
        default: return nil
        }
    }

    nonisolated enum HostKeyAnswer: Sendable, Equatable {
        /// "Add and continue": pin the key, carry on with the handshake.
        case trust
        /// "Continue" (4.2 (9)): trust the key for THIS session only —
        /// nothing is written; the next connection asks again.
        case trustOnce
        /// "Cancel": nothing is written, the session ends.
        case cancel
        /// The session was stopped while the question was open.
        case stopped
    }

    /// The fingerprint `ssh-keygen -lf` prints for the same key (SHA-256 is
    /// CryptoKit's, inside SheepSSH's `SSHHash`).
    static func fingerprint(of key: SSHPublicKey) -> String { key.fingerprintSHA256 }

    static func hostKeyQuestion(key: SSHPublicKey, host: String, port: Int) -> HostKeyQuestion {
        HostKeyQuestion(host: host, port: port, keyType: key.keyType, fingerprint: fingerprint(of: key))
    }

    /// How a first-seen key ended up.
    nonisolated enum FirstUseOutcome: Sendable, Equatable {
        /// The file trusts it now (another tab pinned this very key while we
        /// were connecting or while the question was open). Nothing written.
        case alreadyTrusted
        /// The user said yes and the key was appended.
        case saved
        /// The user said "this time only": trusted, nothing written.
        case trustedOnce
        /// The user said yes; the key is trusted for this session only.
        case notSaved(String)
        /// Starts with `hostKeyRefusedPrefix` (a different key for the host
        /// appeared meanwhile, or the file became unreadable).
        case refused(String)
        /// The user said no. Nothing written.
        case declined
        /// The session was stopped while the question was open. Nothing written.
        case stopped
    }

    /// Trust on first use WITH consent — the whole decision, minus the UI, so
    /// the harness drives the real thing. `global` is the system file's
    /// answer; `path` is ~/.ssh/known_hosts.
    ///
    /// 1. Look at the user file as it is NOW (the connect-time snapshot can
    ///    be seconds old): a key another tab pinned since, or a conflicting
    ///    one, is decided without asking.
    /// 2. Ask. Nothing has been written and no credential has been sent.
    /// 3. On "trust", `pinFirstUse` decides AGAIN under the file lock and
    ///    appends in the same breath: the dialog can stay open for minutes,
    ///    and a different key appearing for the host in that time is a
    ///    CHANGED refusal, not a second pin.
    static func trustOnFirstUse(key: SSHPublicKey, host: String, port: Int, global: KnownHosts.Result,
                                path: String, ask: (HostKeyQuestion) -> HostKeyAnswer) -> FirstUseOutcome {
        var now = KnownHosts(text: "")
        if FileManager.default.fileExists(atPath: path) {
            guard let data = FileManager.default.contents(atPath: path) else {
                return .refused(unreadableKnownHostsRefusal)
            }
            now = KnownHosts(text: String(decoding: data, as: UTF8.self))
        }
        switch hostKeyVerdict(user: now.lookup(host: host, port: port, key: key), global: global) {
        case .trusted: return .alreadyTrusted
        case .refused(let why): return .refused(why)
        case .firstSeen: break
        }
        switch ask(hostKeyQuestion(key: key, host: host, port: port)) {
        case .cancel: return .declined
        case .stopped: return .stopped
        case .trust: break
        case .trustOnce:
            // Nothing is written, but the file is still read AGAIN: the
            // question can stay open for minutes, and a different key
            // pinned for the host meanwhile is a CHANGED refusal, not a
            // reason to carry on with this one.
            var after = KnownHosts(text: "")
            if FileManager.default.fileExists(atPath: path) {
                guard let data = FileManager.default.contents(atPath: path) else {
                    return .refused(unreadableKnownHostsRefusal)
                }
                after = KnownHosts(text: String(decoding: data, as: UTF8.self))
            }
            switch hostKeyVerdict(user: after.lookup(host: host, port: port, key: key), global: global) {
            case .trusted: return .alreadyTrusted
            case .refused(let why): return .refused(why)
            case .firstSeen: return .trustedOnce
            }
        }
        let (verdict, saveError) = pinFirstUse(key: key, host: host, port: port, global: global, path: path)
        switch verdict {
        case .trusted: return .alreadyTrusted
        case .refused(let why): return .refused(why)
        case .firstSeen: return saveError.map { .notSaved($0) } ?? .saved
        }
    }

    /// "Trust This Key Too" — the whole decision for a key that conflicts with
    /// the user's pin, minus the UI (the harness drives it). `refusal` is the
    /// CHANGED / TYPE CHANGED message the connection ends with when the user
    /// does not add the key. Only `.trust` writes, and `pinFirstUse` checks
    /// AGAIN under the file lock that the conflict is still the one the user
    /// was shown before appending (the old lines stay).
    static func trustBesidePin(key: SSHPublicKey, host: String, port: Int, global: KnownHosts.Result,
                               conflict: HostKeyConflict, refusal: String, path: String,
                               ask: (HostKeyQuestion) -> HostKeyAnswer) -> FirstUseOutcome {
        var question = hostKeyQuestion(key: key, host: host, port: port)
        question.conflict = conflict
        switch ask(question) {
        case .stopped: return .stopped
        case .cancel, .trustOnce: return .refused(refusal)
        case .trust: break
        }
        let (verdict, saveError) = pinFirstUse(key: key, host: host, port: port, global: global, path: path,
                                               besidePin: conflict)
        switch verdict {
        case .trusted: return .alreadyTrusted
        case .refused(let why): return .refused(why)
        case .firstSeen: return saveError.map { .notSaved($0) } ?? .saved
        }
    }

    /// The close message for a declined first-seen key. Starts with
    /// "connection cancelled" on purpose: the controller turns that into
    /// "disconnected — cancelled", which auto-reconnect leaves alone (it
    /// would otherwise put the same question straight back up).
    static func declinedHostKeyMessage(_ q: HostKeyQuestion) -> String {
        "connection cancelled — host key not trusted: \(q.target) \(q.keyType) \(q.fingerprint) (nothing was saved)"
    }

#if SHEEPTERM_TESTING
    /// The worker harness points ~/.ssh at a scratch directory, so nothing it
    /// does can reach the real known_hosts.
    nonisolated(unsafe) static var _testSSHDirectory: String?
#endif

    /// nil when the key is trusted (known, or first seen and accepted);
    /// otherwise why not: `.hostKey` (a refusal, starting with
    /// `hostKeyRefusedPrefix`), `.message` (the user declined) or `.stopped`.
    /// `waited` is told how long the user took to answer.
    private func verifyHostKey(_ key: SSHPublicKey, host: String, port: Int, files: KnownHostsFiles,
                               waited: (Duration) -> Void) -> HandshakeFailure? {
        // Fail closed: an unreadable known_hosts must never look like "first
        // connection" — that would silently disable MITM protection and
        // overwrite the stored key.
        guard let user = files.user else { return .hostKey(Self.unreadableKnownHostsRefusal) }
        let global = files.global?.lookup(host: host, port: port, key: key) ?? KnownHosts.Result.notFound
        let userResult = user.lookup(host: host, port: port, key: key)
        switch Self.hostKeyVerdict(user: userResult, global: global) {
        case .trusted: return nil
        case .refused(let why):
            guard let conflict = Self.addableConflict(user: userResult, global: global), let prompt = hostKeyPrompt,
                  isRunning else { return .hostKey(why) }
            let outcome = Self.trustBesidePin(key: key, host: host, port: port, global: global, conflict: conflict,
                                              refusal: why, path: Self.sshDirectory + "/known_hosts") { q in
                let clock = ContinuousClock()
                let asked = clock.now
                defer { waited(asked.duration(to: clock.now)) }
                let cancelled: @Sendable () -> Bool = { [weak self] in !(self?.isRunning ?? false) }
                let answer = keepingRouteAlive { prompt(q, cancelled) }
                return isRunning ? answer : .stopped
            }
            let id = "\(key.keyType) \(Self.fingerprint(of: key))"
            switch outcome {
            case .alreadyTrusted: return nil
            case .saved:
                notice("host key \(id) did not match the pinned key — trusted by you and ADDED to known_hosts beside it")
                return nil
            case .notSaved(let why):
                notice("host key \(id) did not match the pinned key — trusted by you for this session but could NOT be added to known_hosts: \(why)")
                return nil
            case .refused(let why): return .hostKey(why)
            case .stopped: return .stopped
            case .trustedOnce, .declined: return .hostKey(why)
            }
        case .firstSeen: break
        }
        guard isRunning else { return .stopped }
        let question = Self.hostKeyQuestion(key: key, host: host, port: port)
        // No way to ask is no consent: refuse rather than pin silently.
        guard let prompt = hostKeyPrompt else {
            return .hostKey(Self.hostKeyRefusedPrefix + "first connection to \(question.target) — "
                + "\(question.keyType) \(question.fingerprint) is not in known_hosts and there is no way to ask "
                + "whether to trust it. Nothing was saved.")
        }
        let outcome = Self.trustOnFirstUse(key: key, host: host, port: port, global: global,
                                           path: Self.sshDirectory + "/known_hosts") { q in
            let clock = ContinuousClock()
            let asked = clock.now
            defer { waited(asked.duration(to: clock.now)) }
            let cancelled: @Sendable () -> Bool = { [weak self] in !(self?.isRunning ?? false) }
            let answer = keepingRouteAlive { prompt(q, cancelled) }
            // A stop that landed while the question was open wins over the
            // answer: the tab is gone, nothing may be pinned on its behalf.
            return isRunning ? answer : .stopped
        }
        let id = "\(question.keyType) \(question.fingerprint)"
        switch outcome {
        case .alreadyTrusted:
            return nil
        case .saved:
            notice("first connection — host key \(id) trusted and saved to known_hosts")
            return nil
        case .trustedOnce:
            notice("first connection — host key \(id) trusted for this session only (not saved to known_hosts)")
            return nil
        case .notSaved(let why):
            // A failed save must not be silent — the user would otherwise
            // believe the key is pinned when it isn't.
            notice("first connection — host key \(id) trusted for this session but could NOT be saved to known_hosts: \(why)")
            return nil
        case .refused(let why):
            return .hostKey(why)
        case .declined:
            return .message(Self.declinedHostKeyMessage(question))
        case .stopped:
            return .stopped
        }
    }

    /// Trust on first use, race-free: under an exclusive flock on the file
    /// (which also serializes two tabs — flock is per open, not per
    /// process — and any other flock-ing client), re-read it, decide again
    /// and append only if the key is still unknown. Two tabs meeting a new
    /// device at once can therefore not each pin a different key (the
    /// second, possibly a MITM's, would then be trusted forever).
    /// Creates the directory (0700) and the file (0600) when missing.
    /// `besidePin` set = "Trust This Key Too": append only while the file
    /// still shows exactly that conflict (the old lines stay); a file that
    /// changed meanwhile is a refusal, never a silent pin.
    static func pinFirstUse(key: SSHPublicKey, host: String, port: Int, global: KnownHosts.Result,
                            path: String, besidePin: HostKeyConflict? = nil) -> (verdict: HostKeyVerdict, saveError: String?) {
        let directory = (path as NSString).deletingLastPathComponent
        // EEXIST: another tab (or program) made it a moment ago — fine.
        if !FileManager.default.fileExists(atPath: directory), mkdir(directory, 0o700) != 0, errno != EEXIST {
            return (.firstSeen, String(cString: strerror(errno)))
        }
        var writable = true
        var fd = open(path, O_RDWR | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        let openErrno = errno
        if fd < 0, openErrno == EACCES || openErrno == EROFS || openErrno == EPERM {
            // Read-only on purpose? Still decide on what it says.
            writable = false
            fd = open(path, O_RDONLY | O_CLOEXEC)
        }
        guard fd >= 0 else {
            // The create's error, not the read-only fallback's ENOENT: a
            // non-writable ~/.ssh is "Permission denied".
            let why = String(cString: strerror(openErrno))
            return FileManager.default.fileExists(atPath: path) ? (.refused(unreadableKnownHostsRefusal), nil) : (.firstSeen, why)
        }
        defer { close(fd) }

        // The file lock first, waited on by each tab for itself (in
        // parallel, never queued behind another tab's wait): this runs
        // inside the handshake, where neither Stop nor the connect deadline
        // reaches, so it must not wait forever.
        let (locked, lockTimedOut) = lockKnownHostsFile(fd)
        defer { if locked { _ = flock(fd, LOCK_UN) } }
        // Then the in-app lock, held only for read-decide-append: tabs are
        // serialized even where the file system refuses flock.
        return pinLock.withLock { _ -> (verdict: HostKeyVerdict, saveError: String?) in
            var text = [UInt8]()
            var chunk = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let n = chunk.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, off_t(text.count)) }
                if n > 0 { text.append(contentsOf: chunk[0..<n]); continue }
                if n < 0, errno == EINTR { continue }
                if n < 0 { return (.refused(unreadableKnownHostsRefusal), nil) }
                break
            }
            // Decided on the file as it is now even when its lock could not
            // be had: a key another tab pinned meanwhile still wins.
            let current = KnownHosts(text: String(decoding: text, as: UTF8.self))
            let result = current.lookup(host: host, port: port, key: key)
            let verdict = hostKeyVerdict(user: result, global: global)
            if let besidePin {
                if verdict == .trusted { return (.trusted, nil) }
                guard addableConflict(user: result, global: global) == besidePin else {
                    if case .refused = verdict { return (verdict, nil) }
                    return (.refused(hostKeyRefusedPrefix + "the pinned key for this host changed in known_hosts while the question was open — nothing was added. Reconnect to decide again."), nil)
                }
            } else {
                guard verdict == .firstSeen else { return (verdict, nil) }
            }
            guard writable else { return (.firstSeen, "the file is read-only") }
            // Nothing is written without the lock.
            guard !lockTimedOut else { return (.firstSeen, "another program holds ~/.ssh/known_hosts locked") }

            var bytes = Array(KnownHosts.line(host: host, port: port, key: key).utf8)
            if let last = text.last, last != 0x0A { bytes.insert(0x0A, at: 0) }
            // A write cut short is NOT rolled back: OpenSSH's ssh does not
            // flock, and no check-then-truncate is atomic against its
            // appends — a truncate could cut its line and silently unpin a
            // host. The torn bytes are harmless: the parser skips a
            // malformed line, and the next append starts on a fresh line.
            var written = 0
            while written < bytes.count {
                let n = bytes[written...].withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
                if n > 0 { written += n; continue }
                if n < 0, errno == EINTR { continue }
                return (.firstSeen, n < 0 ? String(cString: strerror(errno)) : "the disk took no more bytes")
            }
            return (.firstSeen, nil)
        }
    }

    private static let pinLock = Mutex(())
    /// How long to wait for another program's lock on known_hosts.
    static let knownHostsLockWait: Duration = .seconds(5)

    /// An exclusive flock on known_hosts, polled (never a blocking wait) for
    /// up to `knownHostsLockWait`. Neither locked nor timed out = the file
    /// system does not do flock; `pinLock` still serializes our own tabs.
    private static func lockKnownHostsFile(_ fd: Int32) -> (locked: Bool, timedOut: Bool) {
        let clock = ContinuousClock()
        let giveUp = clock.now.advanced(by: knownHostsLockWait)
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { return (true, false) }
            let e = errno
            if e == EINTR { continue }
            guard e == EWOULDBLOCK || e == EAGAIN else { return (false, false) }     // no flock here: the in-app lock stands
            if clock.now >= giveUp { return (false, true) }
            usleep(50_000)
        }
    }

    // MARK: Known Hosts editor (File → Known Hosts…)

    nonisolated enum KnownHostsRemoval: Equatable, Sendable {
        /// Lines cut from the file. 0 = none of the entries is in it any more
        /// (removed meanwhile); nothing was written then.
        case removed(Int)
        /// Says what went wrong and whether anything was changed.
        case failed(String)
    }

    /// The copy of the file as it was before the last removal, next to it.
    static let knownHostsBackupSuffix = ".sheepterm-bak"

    /// Removes the entries the user picked in the Known Hosts sheet, under
    /// the SAME locks `pinFirstUse` takes (flock on the file, then
    /// `pinLock`), so a tab pinning a new host at that moment is neither
    /// lost nor interleaved. The file is re-read under the lock and the
    /// lines are found again by CONTENT (marker, host field, type, key) —
    /// the sheet's line numbers can be stale. Before anything is changed the
    /// whole file is copied to `known_hosts.sheepterm-bak` (0600). The file
    /// is rewritten IN PLACE (write + truncate): same inode, same mode — a
    /// rename would hand a new file to anyone holding a lock on the old one.
    /// Fails closed: no lock (another program holds it), no read, no backup
    /// = nothing is written.
    static func removeKnownHosts(_ identities: Set<KnownHostsEditor.Identity>,
                                 path: String = sshDirectory + "/known_hosts") -> KnownHostsRemoval {
        guard !identities.isEmpty else { return .removed(0) }
        let name = (path as NSString).abbreviatingWithTildeInPath
        let fd = open(path, O_RDWR | O_CLOEXEC)
        guard fd >= 0 else {
            let e = errno
            return .failed(e == ENOENT ? String(localized: "\(name) no longer exists — nothing was changed.")
                : String(localized: "cannot open \(name) for writing (\(String(cString: strerror(e)))) — nothing was changed."))
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            return .failed(String(localized: "\(name) is not a regular file — nothing was changed."))
        }
        let (locked, timedOut) = lockKnownHostsFile(fd)
        defer { if locked { _ = flock(fd, LOCK_UN) } }
        guard !timedOut else {
            return .failed(String(localized: "another program holds \(name) locked — nothing was changed. Try again in a moment."))
        }
        return pinLock.withLock { _ -> KnownHostsRemoval in
            guard let original = readKnownHosts(fd, from: 0) else {
                return .failed(String(localized: "cannot read \(name) — nothing was changed."))
            }
            let doomed = KnownHostsEditor.lineIndices(holding: identities, in: original)
            guard !doomed.isEmpty else { return .removed(0) }
            var updated = KnownHostsEditor.removing(lineIndices: doomed, from: original)

            let backupPath = path + knownHostsBackupSuffix
            let backupName = (backupPath as NSString).abbreviatingWithTildeInPath
            if let why = writeKnownHostsBackup(original, to: backupPath) {
                return .failed(String(localized: "could not write the backup \(backupName) (\(why)) — nothing was changed."))
            }
            if let why = writeKnownHosts(fd, updated, at: 0) {
                return .failed(String(localized: "writing \(name) failed (\(why)); its previous contents are in \(backupName)."))
            }
            // OpenSSH's ssh appends without flock: bytes it added after our
            // read sit past `original.count`, untouched by the shorter write
            // above — carry them over instead of truncating them away.
            var now = stat()
            if fstat(fd, &now) == 0, Int(now.st_size) > original.count,
               let tail = readKnownHosts(fd, from: original.count), !tail.isEmpty {
                if let why = writeKnownHosts(fd, tail, at: updated.count) {
                    return .failed(String(localized: "writing \(name) failed (\(why)); its previous contents are in \(backupName)."))
                }
                updated += tail
            }
            guard ftruncate(fd, off_t(updated.count)) == 0 else {
                return .failed(String(localized: "truncating \(name) failed (\(String(cString: strerror(errno)))); its previous contents are in \(backupName)."))
            }
            _ = fsync(fd)
            return .removed(doomed.count)
        }
    }

    /// The file from `offset` to its end, or nil on a read error.
    private static func readKnownHosts(_ fd: Int32, from offset: Int) -> [UInt8]? {
        var bytes = [UInt8]()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = chunk.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, off_t(offset + bytes.count)) }
            if n > 0 { bytes.append(contentsOf: chunk[0..<n]); continue }
            if n < 0, errno == EINTR { continue }
            return n < 0 ? nil : bytes
        }
    }

    /// nil on success, otherwise why not.
    private static func writeKnownHosts(_ fd: Int32, _ bytes: [UInt8], at offset: Int) -> String? {
        var written = 0
        while written < bytes.count {
            let n = bytes[written...].withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, off_t(offset + written)) }
            if n > 0 { written += n; continue }
            if n < 0, errno == EINTR { continue }
            return n < 0 ? String(cString: strerror(errno)) : "the disk took no more bytes"
        }
        return nil
    }

    /// The pre-removal copy: private (0600 even when an older backup had
    /// another mode), never through a symlink, flushed before the original
    /// is touched. nil on success.
    private static func writeKnownHostsBackup(_ bytes: [UInt8], to path: String) -> String? {
        let fd = open(path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return String(cString: strerror(errno)) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return "not a regular file" }
        guard fchmod(fd, 0o600) == 0, ftruncate(fd, 0) == 0 else { return String(cString: strerror(errno)) }
        if let why = writeKnownHosts(fd, bytes, at: 0) { return why }
        guard fsync(fd) == 0 else { return String(cString: strerror(errno)) }
        return nil
    }

    /// How to clear a stale pin, by LINE NUMBER. Pointing at `ssh-keygen -R`
    /// sent people into a dead end: OpenSSH 10's ssh-keygen calls any
    /// `ssh-dss` line invalid and then refuses to rewrite the file at all —
    /// and a DSA pin is exactly what an old switch leaves behind. Deleting the
    /// numbered line works whatever the file holds (hashed names included).
    static func removalHint(lines: [Int], reason: String) -> String {
        let sorted = Array(Set(lines)).sorted()
        guard let which = lineList(sorted: sorted) else {
            return "If the device was \(reason), remove its entry from ~/.ssh/known_hosts and reconnect."
        }
        let command = "sed -i '' " + sorted.map { "-e '\($0)d'" }.joined(separator: " ") + " ~/.ssh/known_hosts"
        return "The pinned key is on \(which) of ~/.ssh/known_hosts. If the device was \(reason), delete "
            + (sorted.count == 1 ? "that line" : "those lines") + " (\(command)) and reconnect."
    }

    // MARK: Authentication

    /// None, then public keys (the credential's own key, ssh-agent, then ~/.ssh/id_ed25519, id_ecdsa,
    /// id_rsa — what libssh's publickey_auto tried), then rounds of password
    /// + keyboard-interactive on the SAME connection: a refused password is
    /// asked again ("Wrong password" on the card) for as long as the server
    /// keeps the connection open — it hangs up at its own MaxAuthTries
    /// (OpenSSH 6, network gear usually 3–5) — and the user keeps answering.
    /// `side` names the login for `refusedLogin` / `onConfiguredPasswordRefused`.
    /// `bannerHeading`: a notice printed once before this login's banner
    /// (a jump hop's names the hop); nil = the banner alone.
    private func authenticate(_ link: SSHLink, _ config: SSHConfig, side: RefusedLogin, legacy: Bool, wake: Int32,
                              bannerHeading: String? = nil) -> Bool {
        let auth = SSHUserAuth(transport: link.transport, username: config.username)
        hostKeyRefusedDuringAuth = nil
        // Replies park on the link and are taken one at a time, so whatever
        // follows USERAUTH_SUCCESS in the same read (OpenSSH sends
        // hostkeys-00@openssh.com right after it) stays parked for the
        // connection layer.
        link.parkMessages()
        /// Set once a credential has actually been REFUSED by a live server.
        /// After that, a dropped connection is almost certainly the server
        /// hanging up on too many failures — sshd does exactly that at
        /// MaxAuthTries — and calling that a transport failure would send
        /// auto-reconnect back with the same wrong password.
        var credentialRefused = false

        /// Whether the last drop was the server hanging up (not a timeout).
        var lastDropWasHangUp = false
        /// The exchange in flight carries a password or a typed answer (not a
        /// keyboard-interactive start, not an empty round).
        var credentialInFlight = false
        /// The server closed while the user was still answering (its login
        /// grace time ran out): a lost connection, never a refusal.
        var droppedWhileAsking = false
        /// This login's banner allowance (`LoginBanner.Budget`): every banner
        /// message the server sends before success draws on it.
        var banner = LoginBanner.Budget()
        var bannerHeadingShown = false
        /// Hands one banner message to the terminal, sanitised and within
        /// budget — or a keyboard-interactive name + instruction, or the
        /// words of a password-change request (`LoginBanner`). Nothing after
        /// the tab was stopped.
        func showBanner(_ text: String) {
            let taken = banner.take(text)
            guard isRunning else { return }
            if !taken.lines.isEmpty {
                if let heading = bannerHeading, !bannerHeadingShown {
                    bannerHeadingShown = true
                    notice(heading)
                }
                onBanner?(taken.lines)
            }
            if taken.truncated { notice("login banner truncated") }
        }
        /// Runs `start`, then pumps until the userauth layer answers. A
        /// banner on the way is printed (`showBanner`) and the wait goes on —
        /// it is not an answer, and neither ends the loop nor moves the
        /// deadline. nil = stop
        /// authenticating: tab closed, or the transport died (recorded in
        /// `authTransportError` unless a credential was already refused).
        /// `waitsForPerson`: the answer may wait on a human or a slow
        /// backend — a password or challenge checked against RADIUS/TACACS
        /// with retries, a Duo push approved on a phone — so it gets 90 s,
        /// not the 15 s a plain protocol reply gets.
        /// `carriesCredential`: `start` sends a password or typed answers. The
        /// link is drained FIRST: the card may have been up longer than the
        /// server's LoginGraceTime, and its close (FIN / DISCONNECT) is then
        /// already waiting — sending into it and reading the EOF afterwards
        /// read as "the server hung up on this password".
        func exchange(waitsForPerson: Bool = false, carriesCredential: Bool = false,
                      _ start: () throws -> Void) -> [SSHUserAuth.Event]? {
            if carriesCredential {
                do {
                    try link.step(timeoutMS: 0, wake: wake, extra: [])
                } catch {
                    return droppedBeforeAnswer(error)
                }
            }
            credentialInFlight = carriesCredential
            defer { credentialInFlight = false }
            do {
                try start()
            } catch {
                return transportDied(error)
            }
            var events: [SSHUserAuth.Event] = []
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(waitsForPerson ? 90 : 15))
            while true {
                while events.isEmpty, let payload = link.nextParked() {
                    do {
                        for event in try auth.handle(payload) {
                            if case .banner(let text) = event { showBanner(text) } else { events.append(event) }
                        }
                    } catch {
                        return transportDied(error)
                    }
                }
                if !events.isEmpty { return events }
                guard isRunning else { return nil }
                if clock.now >= deadline { return transportDied(SSHLink.Failure.socket("timed out waiting for the server")) }
                do {
                    try link.step(timeoutMS: 200, wake: wake, extra: [])
                } catch {
                    return transportDied(error)
                }
            }
        }
        /// The link died while the user was answering, before the answer went
        /// out: "connection lost", whatever was refused earlier — and nothing
        /// is blamed on a saved password.
        func droppedBeforeAnswer(_ error: Error) -> [SSHUserAuth.Event]? {
            if let refusal = Self.hostKeyRefusal(in: error), isRunning {
                hostKeyRefusedDuringAuth = refusal
                return nil
            }
            droppedWhileAsking = true
            if isRunning {
                authTransportError = "connection lost during authentication: the server closed the connection while waiting for the answer (\(Self.describe(error)))"
            }
            return nil
        }
        func transportDied(_ error: Error) -> [SSHUserAuth.Event]? {
            if let refusal = Self.hostKeyRefusal(in: error), isRunning {
                hostKeyRefusedDuringAuth = refusal
                return nil
            }
            if case SSHLink.Failure.closedByPeer = error { lastDropWasHangUp = true }
            if case .disconnectedByServer? = error as? SSHTransportError { lastDropWasHangUp = true }
            if case .transport(.disconnectedByServer)? = error as? UserAuthError { lastDropWasHangUp = true }
            // A server that hangs up IN REPLY to a password (or a challenge
            // answer) refused it — sshd does that for the attempt that
            // reaches MaxAuthTries, some network gear for the first wrong
            // one. That is "authentication failed", not a lost link.
            if credentialInFlight, lastDropWasHangUp { credentialRefused = true }
            if isRunning, !credentialRefused {
                authTransportError = "connection lost during authentication: \(Self.describe(error))"
            }
            return nil
        }

        // Stop before each attempt when the tab was closed.
        guard isRunning else { return false }
        guard let service = exchange({ try auth.requestService() }), service.contains(.serviceAccepted) else { return false }
        guard isRunning, let none = exchange({ try auth.tryNone() }) else { return false }
        if none.contains(.success) { return true }
        var methods: [String] = []
        if case .failure(_, let offered, _)? = none.first { methods = offered }

        // One loop, driven by what the server offers NOW (its list after
        // every answer): keys while it takes publickey and some are left,
        // then password and keyboard-interactive — only those it lists (a
        // method it does not list always fails and still counts against
        // MaxAuthTries). An empty list tells us nothing: try all, as libssh
        // did. A partial success (sshd AuthenticationMethods) is not a
        // refusal: the loop simply follows the new list — password,publickey
        // goes back for a key, publickey,keyboard-interactive to the OTP.
        func offers(_ method: String) -> Bool { methods.isEmpty || methods.contains(method) }
        func note(_ events: [SSHUserAuth.Event]) -> (success: Bool, partial: Bool) {
            if events.contains(.success) { return (true, false) }
            if case .failure(_, let next, let partial)? = events.first {
                if !next.isEmpty { methods = next }
                return (false, partial)
            }
            return (false, false)
        }

        // Keys: the agent's, then ~/.ssh/id_*, each asked about first so an
        // agent is not asked to sign for a key the server will refuse. A key
        // is marked tried only when actually offered (the next factor of
        // publickey,publickey needs a different one).
        let preferences: AlgorithmPreferences = legacy ? .legacy : .modern
        var signers: [SSHSigner]?
        var tried = Set<[UInt8]>()
        var keysRefused = 0
        func loadSigners() -> [SSHSigner] {
            if let signers { return signers }
            var loaded: [SSHSigner] = []
            if let identity = config.identity, config.authMethod.offersCredentialKey {
                // The key the user put on this login comes first. One that
                // will not load (a wrong passphrase saved, a file the vault
                // holds from another build) is named, never a silent skip.
                let name = config.identityName.isEmpty ? "credential" : config.identityName
                do { loaded += try SSHIdentity.signers(identity, label: "key of “\(name)”") { notice($0) } }
                catch { notice("key of “\(name)” could not be used (\(error)) — skipped") }
            }
            if config.authMethod == .key, config.identity == nil {
                notice("this host logs in with a key, but its credential has none")
            }
            guard config.authMethod.offersAgentAndFiles else { signers = loaded; return loaded }
            if let socket = SSHAgent.socketPath, let identities = try? SSHAgent.identities(socketPath: socket) {
                // A signature may wait up to a minute for the user's
                // approval; closing the tab must still end it.
                for identity in identities { identity.shouldCancel = { [weak self] in !(self?.isRunning ?? false) } }
                loaded += identities
            }
            for entry in DefaultIdentities.load(directory: Self.sshDirectory) {
                if case .ready(let signer) = entry { loaded.append(signer) }
            }
            signers = loaded
            return loaded
        }
        func keyStage() -> AuthStep {
            for signer in loadSigners() where !tried.contains(signer.publicKey.blob) {
                guard isRunning else { return .stop }
                guard offers("publickey") else { return .exhausted }
                tried.insert(signer.publicKey.blob)
                guard let algorithm = publicKeyAlgorithm(for: signer.publicKey, accepted: preferences.hostKeys,
                                                         serverSignatureAlgorithms: link.transport.serverSignatureAlgorithms)
                else { continue }
                guard let query = exchange({ try auth.queryPublicKey(signer.publicKey, algorithm: algorithm) }) else { return .stop }
                guard query.contains(.publicKeyAcceptable(signer.publicKey)) else {
                    // Not a refused CREDENTIAL (the user typed nothing): a
                    // later drop stays "connection lost"; only a hang-up
                    // right here gets the MaxAuthTries hint below.
                    keysRefused += 1
                    _ = note(query)
                    continue
                }
                var signError: Error?
                guard let result = exchange({
                    do { try auth.tryPublicKey(signer, algorithm: algorithm) } catch UserAuthError.signer(let e) { signError = e; throw e }
                }) else {
                    if signError != nil, isRunning {
                        // The agent (or key) could not sign: not a dead link.
                        authTransportError = nil
                        notice("\(signer.label): could not sign — skipped")
                        continue
                    }
                    return .stop
                }
                let outcome = note(result)
                if outcome.success { notice("authenticated with public key"); return .success }
                if outcome.partial { return .partial }
            }
            return .exhausted
        }

        /// The password, once the server has accepted it (as the login or as
        /// one factor of several): saved once, when the whole login succeeds.
        var passwordToSave: String?
        func succeeded() -> Bool {
            if let passwordToSave { onPasswordWorked?(config.username, passwordToSave) }
            return true
        }
        var password = config.password
        /// `password` is still the one the session was started with (a saved
        /// credential or the session cache), not one typed at the card.
        var passwordIsConfigured = config.password?.isEmpty == false
        /// …and it went to the server.
        var configuredPasswordSent = false
        /// The configured password was refused: the app forgets it (once).
        func configuredPasswordRefused() {
            // Accepted as one factor of several: what was refused is the code.
            guard passwordIsConfigured, configuredPasswordSent, passwordToSave == nil else { return }
            passwordIsConfigured = false
            configuredRefusedThisRun.append(side)
            onConfiguredPasswordRefused?(side)
        }
        /// Rounds refused so far on this connection. The first question of a
        /// round after a refusal carries `rejected` ("Wrong password").
        var failedRounds = 0
        /// A question was already asked in this round (only its first one is
        /// the retry; an OTP after a re-typed password is a new question).
        var askedThisRound = false
        /// The user typed an answer this round (a password, a code).
        var answeredThisRound = false
        /// Whether an already-accepted password may answer a later password
        /// prompt; off once a round failed that way.
        var reuseAccepted = true
        var acceptedReuseFailures = 0
        /// The server said the password expired (PASSWD_CHANGEREQ).
        var changeRequested = false
        /// Asked for only when something will actually use it.
        func needPassword() -> String? {
            if let password, !password.isEmpty {
                if passwordIsConfigured { configuredPasswordSent = true }
                return password
            }
            let rejected = failedRounds > 0 && !askedThisRound
            askedThisRound = true
            let ask = passwordPrompt, question = "Password for \(config.username)@\(config.host)"
            guard let entered = keepingRouteAlive({ ask?(question, rejected) }), !entered.isEmpty else {
                authCancelled = true
                return nil
            }
            password = entered
            passwordIsConfigured = false
            answeredThisRound = true
            return entered
        }
        /// A keyboard-interactive question that is not the password.
        func askChallenge(_ display: String, secure: Bool) -> String? {
            let rejected = failedRounds > 0 && !askedThisRound
            askedThisRound = true
            let ask = challengePrompt
            guard let entered = keepingRouteAlive({ ask?(display, secure, rejected) }) else { return nil }
            answeredThisRound = true
            return entered
        }

        /// Ends the attempt after a failed exchange; when the server hung up
        /// after refusing keys, says the likely cause (MaxAuthTries is spent
        /// by every refused key, before any password is typed).
        func hungUp() -> Bool {
            // A hang-up right after a refusal is the server's MaxAuthTries:
            // the password it refused is as wrong as one refused politely.
            if credentialRefused, !droppedWhileAsking { configuredPasswordRefused() }
            if keysRefused > 0, lastDropWasHangUp, isRunning {
                notice("the server hung up after refusing \(keysRefused) key(s) — too many keys in the agent for its MaxAuthTries?")
            }
            return false
        }

        /// Refused rounds in a row in which the user typed nothing (a saved
        /// password, a reused one): three end it, as the old fixed cap did —
        /// rounds the user answers go on until the server hangs up.
        var unattendedFailures = 0
        // Bounded however the server answers: one that says "partial
        // success" forever must not spin this loop, nor one that never
        // hangs up on a user who keeps typing wrong passwords.
        for _ in 0..<24 {
            guard isRunning else { return false }
            askedThisRound = false
            answeredThisRound = false

            if offers("publickey"), config.authMethod != .password {
                switch keyStage() {
                case .success: return succeeded()
                case .partial: continue
                case .stop:
                    return hungUp()
                case .exhausted: break
                }
            }

            let tryPassword = offers("password") && passwordToSave == nil && config.authMethod.allowsPassword
            let tryInteractive = offers("keyboard-interactive") && config.authMethod.allowsPassword
            guard tryPassword || tryInteractive else {
                if !config.authMethod.allowsPassword {
                    notice("no key this host takes was accepted — Authentication is \(config.authMethod.rawValue), so no password is asked")
                    return false
                }
                notice("the server accepts only: \(methods.joined(separator: ", ")) — no key it takes was found")
                return false
            }

            if tryPassword {
                guard let currentPassword = needPassword() else { return false }
                guard let result = exchange(waitsForPerson: true, carriesCredential: true, { try auth.tryPassword(currentPassword) }) else { return hungUp() }
                if case .passwordChangeRequested(let prompt)? = result.first {
                    // The password method cannot change it (SheepTerm does not
                    // speak PASSWD_CHANGEREQ). Keyboard-interactive can — PAM
                    // asks "New password:" there — so go on if offered; else
                    // every further try would fail and count toward lockout.
                    // The server's own words first (the banner path), then ours.
                    showBanner(prompt)
                    credentialRefused = true
                    changeRequested = true
                    guard offers("keyboard-interactive") else {
                        notice("the device says this password has expired — change it on the device, then reconnect")
                        return false
                    }
                } else {
                    let outcome = note(result)
                    if outcome.success { passwordToSave = currentPassword; return succeeded() }
                    if outcome.partial { passwordToSave = currentPassword; continue }
                    // The server ANSWERED: a hang-up after this is
                    // MaxAuthTries, not the network.
                    credentialRefused = true
                }
            }

            var usedPassword = false
            var answeredWithAccepted = false
            /// The user typed something this round (an OTP, a new password).
            var typedAnswer = false
            /// What the user typed at "New password:" — the password from
            /// now on, if the change goes through.
            var newPassword: String?
            // Same round, same password, into keyboard-interactive after the
            // password method refused it — kept on purpose (as libssh did):
            // TACACS gear often lists both and only takes it this way.
            if tryInteractive, offers("keyboard-interactive") {
                // Old network gear + TACACS very often use it. Rounds that
                // asked nothing: a server may send one informational round
                // before the real one; one that sends them forever would pin
                // the tab in an exchange only closing it could end.
                var emptyRounds = 0
                // The first reply may already wait on AAA failover or a push.
                guard var interactive = exchange(waitsForPerson: true, { try auth.startKeyboardInteractive() }) else { return hungUp() }
                while case .infoRequest(let request)? = interactive.first {
                    guard isRunning else { return false }
                    // Its name and instruction are for the person (PAM's "expires
                    // in 3 days", a disclaimer): printed like the banner, before
                    // the card asks this round's prompts. Not twice in a login.
                    showBanner(LoginBanner.interactiveText(name: request.name, instruction: request.instruction))
                    if request.prompts.isEmpty {
                        emptyRounds += 1
                        if emptyRounds > 8 {
                            notice("keyboard-interactive: the server keeps asking nothing — giving up")
                            return false
                        }
                    }
                    var answers: [String] = []
                    for prompt in request.prompts {
                        let normalized = prompt.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        let kind = Self.classifyPrompt(normalized)
                        let asksAdditionalFactor = kind.additionalFactor
                        // "New password:" / "Retype new password:" (a PAM
                        // expiry flow) must come from the user: answering
                        // them with the old one fails, or quietly "changes"
                        // it to itself.
                        let asksNewPassword = kind.newPassword
                        let isPasswordPrompt = !prompt.echo
                            && (normalized.contains("password") || (request.prompts.count == 1 && normalized.isEmpty))
                            && !asksAdditionalFactor && !asksNewPassword
                        // The password answers a password prompt: the one the
                        // server already accepted as an earlier factor, else
                        // the known one, else asked for here.
                        if isPasswordPrompt {
                            if let accepted = passwordToSave, reuseAccepted {
                                answers.append(accepted)
                                answeredWithAccepted = true
                            } else if passwordToSave != nil {
                                // A round already failed with it: this prompt
                                // wants something else (a second backend).
                                let display = prompt.text.isEmpty ? String(localized: "Password for \(config.username)@\(config.host)") : prompt.text
                                guard let entered = askChallenge(display, secure: true) else {
                                    authCancelled = true
                                    return false
                                }
                                answers.append(entered)
                            } else {
                                guard let currentPassword = needPassword() else { return false }
                                answers.append(currentPassword)
                                usedPassword = true
                            }
                        } else {
                            let display = prompt.text.isEmpty
                                ? String(localized: "Authentication challenge for \(config.username)@\(config.host)")
                                : prompt.text
                            guard let entered = askChallenge(display, secure: !prompt.echo) else {
                                authCancelled = true
                                return false
                            }
                            answers.append(entered)
                            typedAnswer = true
                            if asksNewPassword, !prompt.echo { newPassword = entered }
                        }
                    }
                    guard let next = exchange(waitsForPerson: true, carriesCredential: !answers.isEmpty, { try auth.respond(answers) }) else { return hungUp() }
                    interactive = next
                }
                let outcome = note(interactive)
                // Only a password that actually answered is saved: a denied
                // password followed by a successful OTP challenge used to
                // cache the DENIED one.
                if outcome.success || outcome.partial, usedPassword { passwordToSave = password }
                if outcome.success || outcome.partial, let newPassword {
                    passwordToSave = newPassword
                    password = newPassword
                    notice("password changed on the device — if this host uses a saved credential, update it there too")
                }
                if outcome.success { return succeeded() }
                if outcome.partial { continue }
                credentialRefused = true
                // The accepted password is suspect at once when it was all
                // that was sent; with a code typed too, the code was likely
                // wrong — but not twice (a second backend may want another).
                if answeredWithAccepted {
                    acceptedReuseFailures += 1
                    if !typedAnswer || acceptedReuseFailures >= 2 { reuseAccepted = false }
                }
            }

            if changeRequested {
                // Keyboard-interactive could not change it either: every
                // further round would fail too and count toward lockout.
                notice("the device says this password has expired — change it on the device, then reconnect")
                return false
            }
            failedRounds += 1
            if answeredThisRound {
                unattendedFailures = 0
            } else {
                unattendedFailures += 1
                if unattendedFailures >= 3 { return false }
            }
            notice("authentication failed — try again")
            // Re-ask the password only if it may be what was wrong: not when
            // only a one-time code was refused. The refused one is dropped
            // here — never kept, never offered again, never logged; one the
            // session was started with is also dropped from the app's cache.
            if tryPassword || usedPassword {
                configuredPasswordRefused()
                password = nil
            }
        }
        notice("authentication did not converge — giving up")
        return false
    }

    // MARK: Channel setup helpers

    /// Pumps until `done(events so far)`; connection events are collected
    /// into `collecting` (the caller replays the ones it did not consume).
    private func waitFor(_ link: SSHLink, _ connection: SSHConnection, wake: Int32,
                         collecting: inout [SSHConnection.Event],
                         until done: ([SSHConnection.Event]) -> Bool) -> Result<Void, HandshakeFailure> {
        let clock = ContinuousClock()
        // 90 s, not 15: IOS/NX-OS hold the shell's CHANNEL_SUCCESS until
        // "aaa authorization exec" finishes, and a TACACS+ failover alone can
        // take longer than 15 s (OpenSSH sets no deadline here at all).
        let deadline = clock.now.advanced(by: .seconds(90))
        // What arrives meanwhile is held until setup ends; the window cannot
        // slow a server that floods instead of answering (it is topped up as
        // data arrives), so the hold is capped.
        var heldBytes = 0
        while true {
            let events = connection.takeEvents()
            for case .data(_, let bytes) in events { heldBytes += bytes.count }
            for case .extendedData(_, let bytes) in events { heldBytes += bytes.count }
            collecting += events
            if done(collecting) { return .success(()) }
            if heldBytes > 4 << 20 {
                return .failure(.message("the server sent more than 4 MiB before the session was set up"))
            }
            guard isRunning else { return .failure(.stopped) }
            if clock.now >= deadline { return .failure(.message("timed out waiting for the server")) }
            do {
                try link.step(timeoutMS: 200, wake: wake, extra: [])
            } catch {
                // What the link routed just before failing (the device's last
                // words, EOF, CLOSE) is kept for the caller to show.
                collecting += connection.takeEvents()
                return .failure(Self.handshakeFailure(error))
            }
        }
    }

    /// Sends a want-reply channel request and waits for its answer. nil means
    /// the session is over (already reported).
    private func requestAndWait(_ name: String, _ link: SSHLink, _ connection: SSHConnection, _ channel: UInt32,
                                wake: Int32, collecting: inout [SSHConnection.Event],
                                send: () throws -> Void) -> Bool? {
        /// Shows what the device printed (typically "All lines are busy" on a
        /// VTY-full box — the actual explanation) before a setup close.
        func showOutput() {
            for event in collecting {
                switch event {
                case .data(channel, let bytes), .extendedData(channel, let bytes): onData?(bytes)
                default: break
                }
            }
            collecting.removeAll { if case .data(channel, _) = $0 { return true }
                                   if case .extendedData(channel, _) = $0 { return true }; return false }
        }
        func channelEnded() -> Bool {
            collecting.contains { if case .closed(channel) = $0 { return true }; if case .eof(channel) = $0 { return true }; return false }
                || !connection.isOpen(channel)
        }
        if channelEnded() {
            showOutput()
            closeSession("the server closed the channel before \(name)")
            return nil
        }
        do {
            try send()
        } catch {
            if let refusal = Self.hostKeyRefusal(in: error) { closeSession(refusal, hostKeyRefusal: true); return nil }
            closeSession("\(name) failed: \(Self.describe(error))")
            return nil
        }
        var answer: Bool?
        let outcome = waitFor(link, connection, wake: wake, collecting: &collecting) { events in
            for event in events {
                if case .channelRequestReply(channel, name, let ok) = event { answer = ok; return true }
                if case .closed(channel) = event { return true }
            }
            return false
        }
        collecting.removeAll { if case .channelRequestReply(channel, name, _) = $0 { return true }; return false }
        switch outcome {
        case .failure(let failure):
            showOutput()
            report(failure, prefix: "\(name) failed: ")
            return nil
        case .success:
            // A reply and the close can arrive in one read: the reply alone
            // must not send the next request to a channel that is gone.
            guard let answer, !channelEnded() else {
                showOutput()
                closeSession("the server closed the channel during \(name)")
                return nil
            }
            return answer
        }
    }

    // MARK: Interactive phase

    private func deliver(_ event: SSHConnection.Event, channel: UInt32, forwarder: AgentForwarder?,
                         ports: PortForwarder?, connection: SSHConnection) {
        // A Files tab's channel events are its bridge's.
        if let id = SSHChannelBridge.channel(of: event), id != channel,
           let bridge = state.withLock({ $0.bridges.first { $0.owns(id) } }) {
            bridge.deliver(event, connection: connection)
            return
        }
        // A port-forward channel's events are the port forwarder's.
        if let ports {
            switch event {
            case .channelOpened(let id) where ports.owns(id):
                try? ports.channelOpened(id, connection: connection)
                return
            case .channelOpenFailed(let id, let reason, let description) where ports.owns(id):
                ports.channelOpenFailed(id, reason: reason, description: description)
                return
            case .data(let id, let bytes) where ports.owns(id):
                try? ports.received(id, bytes, connection: connection)
                return
            case .extendedData(let id, let bytes) where ports.owns(id):
                // Not the forwarded stream, but it used the window: give it
                // back, or enough of it stalls the forward (6.2 (15)).
                try? connection.consumed(id, bytes.count)
                return
            case .remoteForwardReply(let token, let success, let port):
                ports.remoteForwardReply(token: token, success: success, port: port)
                return
            case .forwardedChannelOpened(let id, _, let port, _, _):
                try? ports.forwardedChannelOpened(id, port: port, connection: connection)
                return
            case .eof(let id) where ports.owns(id):
                ports.channelEOF(id)
                return
            case .closed(let id) where ports.owns(id):
                ports.channelClosed(id)
                return
            default:
                break
            }
        }
        switch event {
        case .data(let id, let bytes) where id == channel:
            onData?(bytes)
        case .extendedData(let id, let bytes) where id == channel:
            // stderr goes to the terminal too, as it did.
            onData?(bytes)
        case .data(let id, let bytes):
            forwarder?.received(id, bytes, connection: connection)
        case .agentChannelOpened(let id):
            // No forwarder (the auth-agent-req was refused after the server
            // already opened one): close it, or the far end waits forever.
            if let forwarder {
                do { try forwarder.channelOpened(id, connection: connection) } catch {}
            } else {
                try? connection.close(id)
            }
        case .eof(let id) where id != channel:
            forwarder?.channelEOF(id)
        case .closed(let id) where id != channel:
            forwarder?.channelClosed(id)
        default:
            break
        }
    }

    /// Why the interactive loop ended. A host key refused on rekey must reach
    /// closeSession as a refusal (auto-reconnect stops), not as quoted text.
    nonisolated private struct LoopFailure {
        let message: String
        var hostKeyRefusal = false
    }

    /// Returns an error message when the session died from a local failure,
    /// nil for a normal/remote close.
    ///
    /// Waiting happens in poll() on the socket, the self-pipe and any agent
    /// sockets, so typing has zero added latency. An idle session sleeps
    /// until its next keepalive is due (`idleTimeoutMS`) — about one wake a
    /// minute instead of one a second; everything else that needs the loop
    /// pokes the self-pipe.
    private func ioLoop(link: SSHLink, connection: SSHConnection, channel: UInt32, pipeRead: Int32,
                        forwarder: AgentForwarder?, ports: PortForwarder?, watcher: SessionPathWatcher) -> LoopFailure? {
        // ContinuousClock, not Date: these are internal deadlines, and a wall
        // clock can jump (NTP, time zone, a laptop lid closed and reopened).
        let clock = ContinuousClock()
        var lastKeepalive = clock.now
        // Liveness. A link can die without anyone hanging up — a firewall that
        // drops the flow, a middlebox that keeps ACKing an association it has
        // already forgotten, an RST that arrives out of window during a flood
        // and is discarded. A black-holed session was once measured accepting
        // 328 typed lines over five and a half minutes with the status bar
        // still saying "ssh2".
        //
        // The probe is keepalive@openssh.com with want_reply, which RFC 4254
        // requires an answer to (REQUEST_FAILURE, since nobody knows the
        // name). Three of those with no inbound byte in between means the peer
        // is gone. (Under libssh every probe had to be sent twice — its
        // ssh_send_keepalive put nothing on the wire on alternate calls.
        // SheepSSH sends every one.)
        //
        //  - The first two probes go at 1 s and 15 s, so a session that lives
        //    a quarter of a minute is covered. A link that dies before THAT
        //    cannot be caught this way — there is no evidence yet that this
        //    device answers probes, and disconnecting on a guess is worse than
        //    the bug. TCP keepalive covers every peer that stops ACKing.
        //  - Arming on "any inbound after a probe" can be fooled by output
        //    that merely happened to arrive. Two answers inside a one-second
        //    window are asked for before the deadline is armed, so a device
        //    that ignores global requests is never held to it and never
        //    disconnected for being quiet — the one failure a liveness check
        //    must not have.
        var probesSinceInbound = 0
        var probeConfirmations = 0
        var replyWindowEnds: ContinuousClock.Instant?
        var probesSent = 0
        var armed: Bool { probeConfirmations >= 2 }
        func noteInbound() {
            if let window = replyWindowEnds, clock.now <= window {
                probeConfirmations += 1
                replyWindowEnds = nil
            }
            probesSinceInbound = 0
        }
        /// 1 s, then 15 s, then every 60 s (`probeSchedule`).
        let schedule = Self.probeSchedule
        func probeInterval() -> Duration {
            switch probesSent {
            case 0: return schedule.first
            case 1: return schedule.second
            default: return schedule.every
            }
        }
        func probeDue() -> Bool { lastKeepalive.duration(to: clock.now) > probeInterval() }
        /// Channel data waiting for the server's window. Input is moved from
        /// the worker's (bounded) queue into the channel only while this is
        /// small, so a stalled link fills the bounded queue — and the user is
        /// told — instead of an unbounded one.
        let channelHighWater = Self.channelHighWater
        var lastProgress = clock.now
        /// Bytes the socket has accepted: progress is this moving, not the
        /// channel backlog shrinking (the backlog is refilled to the
        /// high-water mark every pass while input waits, and bytes sealed
        /// onto a wedged socket are not sent).
        var lastSocketBytes = link.socketBytesWritten
        /// The same for input waiting on the device's window: progress is
        /// channel DATA going out — our own keepalives every 60 s must not
        /// count, or they reset the clock just before it runs out.
        var lastWindowProgress = clock.now
        var lastDataSent = connection.dataSent(channel)
        /// What the previous pass saw waiting. Both stall clocks run from the
        /// pass that FIRST sees bytes waiting, never from the last pass that
        /// saw none: since the idle loop sleeps until its next probe
        /// (6.1 (62)) that pass can be a whole probe interval back, and the
        /// keepalive this pass has just sealed — not yet offered to the
        /// socket — then read as "nothing sent for 60 s". On a link that
        /// answers a probe within a millisecond or so (loopback, a LAN
        /// switch) an idle session was dropped at its first 60 s probe.
        var wasSealedWaiting = false
        var wasWindowWaiting = false
        /// What the UI was last told about the forwards.
        var lastForwardStatus: [ForwardStatus] = []
        // The UI's list goes when the session does, however it ends.
        defer { if !lastForwardStatus.isEmpty { onForwards?([]) } }
        /// Delivers every pending connection event; true when the session
        /// channel reached EOF or CLOSE.
        func drainEvents() -> Bool {
            var ended = false
            for event in connection.takeEvents() {
                deliver(event, channel: channel, forwarder: forwarder, ports: ports, connection: connection)
                switch event {
                case .eof(channel), .closed(channel): ended = true
                default: break
                }
            }
            return ended
        }

        link.route = { try connection.handle($0) }
        while isRunning {
#if SHEEPTERM_TESTING
            _testLoopPasses.add(1, ordering: .relaxed)
#endif
            // The one network death the socket cannot report: this Mac moved
            // off the network the connection was established from, and no
            // interface holds the local address any more. Checked first —
            // the watcher's wake write made poll() return just now, and the
            // keepalive clocks further down own every slower death. The
            // path monitor stays silent when only the address changes (new
            // DHCP lease on the same subnet, a rotated IPv6 temporary
            // address), so the watcher also looks every 5 s on its own
            // (`SessionPathWatcher.Hub`, one timer for every session) — no
            // wake of this loop for it; the verdict still waits out the
            // watcher's grace and then pokes the self-pipe.
            if let lost = watcher.lostConnection() { return .init(message: lost) }
            do {
                if probeDue() {
                    try connection.sendKeepalive()
                    lastKeepalive = clock.now
                    probesSent += 1
                    probesSinceInbound += 1
                    replyWindowEnds = clock.now.advanced(by: .seconds(1))
                    if armed, probesSinceInbound >= 3 {
                        return .init(message: "no answer to three keepalives — connection lost")
                    }
                }

                // Events first: after the server's CLOSE the channel is gone,
                // and a write or resize to it would turn a normal logout
                // into an error.
                if drainEvents() || !connection.isOpen(channel) { return nil }

                // Everything not yet on the socket counts: bytes the
                // transport holds during a rekey the server never finishes,
                // or sealed bytes a black-holed socket will not take, must
                // not grow unseen (or dodge the stall check below). Agent
                // replies may go AgentForwarder.maximumUnsent above this, so
                // a paste never starves a signature request. (Input is one
                // FIFO: a Ctrl-C typed during a paste still follows the rest
                // of the paste — this bounds only what is past the queue.)
                // Refill in packet-sized steps, not whatever the socket just
                // took: a slow link would otherwise seal a stream of tiny
                // packets, each with its own header, padding and MAC.
                let room = channelHighWater - connection.pendingOutput(channel) - link.unsentBytes
                if room >= SSHConnection.maxPacket {
                    let writes = takeWrites(limit: room)
                    if !writes.isEmpty { try connection.write(channel, writes) }
                }
                // Stall deadline, not a batch deadline: a big paste on a slow
                // link needs steady progress, which is fine — only give up
                // when NOTHING reaches the socket for 60 s while bytes are
                // sealed for it (or held by a rekey that never finishes).
                let sealedWaiting = link.unsentBytes > 0
                if !sealedWaiting || !wasSealedWaiting || link.socketBytesWritten > lastSocketBytes { lastProgress = clock.now }
                wasSealedWaiting = sealedWaiting
                lastSocketBytes = link.socketBytesWritten
                // Input waiting only for the device's window is flow control
                // while keepalive replies prove the device alive (a switch in
                // a two-minute `write memory` stops reading). With nothing
                // proving it alive, no channel data out for 60 s is a stall —
                // a device that ignores keepalives and never reopens its
                // window would otherwise hang "connected" forever.
                let windowWaiting = !armed && connection.pendingOutput(channel) > 0
                let dataSent = connection.dataSent(channel)
                if !windowWaiting || !wasWindowWaiting || dataSent != lastDataSent { lastWindowProgress = clock.now }
                wasWindowWaiting = windowWaiting
                lastDataSent = dataSent
                if (sealedWaiting && lastProgress.duration(to: clock.now) > Self.writeStallLimit)
                    || (windowWaiting && lastWindowProgress.duration(to: clock.now) > Self.writeStallLimit) {
                    return .init(message: "write stalled for 60 s — connection wedged?")
                }

                if let resize = takeResize() {
                    try connection.windowChange(channel, columns: resize.cols, rows: resize.rows)
                    state.withLock { $0.appliedResize = resize }
                }

                // Agent traffic rides the same session.
                try forwarder?.pump(connection: connection, unsentBytes: { link.unsentBytes })
                // So do port forwards — after the session's own input, which
                // they never starve (their budget stops above its 256 KiB).
                if let ports {
                    let toggles = state.withLock { s -> [(ForwardRule, Bool)] in
                        defer { s.pendingForwardToggles.removeAll() }
                        return s.pendingForwardToggles
                    }
                    for (rule, enabled) in toggles {
                        try ports.setEnabled(rule, enabled, connection: connection)
                        notice((enabled ? "forward started: " : "forward stopped: ") + rule.label)
                    }
                    try ports.pump(connection: connection, unsentBytes: { link.unsentBytes })
                    for message in ports.takeNotices() { notice(message) }
                    let status = ports.status
                    if status != lastForwardStatus {
                        lastForwardStatus = status
                        onForwards?(status)
                    }
                }

                // Files tabs on this connection: after the session's input
                // and the forwards, and always BELOW the line the terminal's
                // own input needs (room ≥ one packet): with the old 512 KiB
                // budget an upload over a slow link kept the backlog above it
                // and typing in the tab waited for the whole upload (review
                // 5.0 (58): 35.7 s for one echo at 1 MB/s).
                let bridges = state.withLock { s -> [SSHChannelBridge] in
                    s.bridges.removeAll { $0.isFinished }
                    return s.bridges
                }
                for bridge in bridges {
                    bridge.service(connection: connection, unsentBytes: { link.unsentBytes },
                                   unsentLimit: Self.bridgeUnsentLimit)
                }

                // Liveness counts whole authenticated packets, not bytes: a
                // corrupted stream being discarded must not look alive.
                let before = link.transport.packetsReceived
                // An agent tunnel held back by the unsent budget is not
                // polled, and step's own flush may free it: look again soon.
                // A forward waiting on a full client socket (its writability
                // is not in the poll set) or on the unsent budget: the same.
                let prompt = forwarder?.wantsPromptPump == true || ports?.wantsPromptPump == true
                    || bridges.contains { $0.wantsPromptPump }
                // Idle = nothing waits on a clock but the next probe: no input
                // queued (the refill above may have left some for want of
                // room — step's own flush can make room without any event),
                // nothing sealed or held for the socket (the stall clock),
                // nothing waiting on the device's window. Anything else keeps
                // the one-second tick it always had; what changes the answer
                // from outside (write, resize, a forward toggle, a Files tab,
                // stop, the path watcher, the Mac waking) pokes the pipe.
                let idle = !prompt && !sealedWaiting && connection.pendingOutput(channel) == 0
                    && state.withLock({ $0.pendingWrites.isEmpty })
                let timeout = prompt ? 50
                    : idle ? Self.idleTimeoutMS(untilProbe: probeInterval() - lastKeepalive.duration(to: clock.now))
                    : 1000
                try link.step(timeoutMS: timeout, wake: pipeRead,
                              extra: (forwarder?.descriptors ?? []) + (ports?.descriptors ?? []))
                if link.transport.packetsReceived > before { noteInbound() }
            } catch SSHLink.Failure.closedByPeer {
                // Output that came with the hang-up is delivered; a hang-up
                // after the shell's own EOF/close is a normal end.
                return drainEvents() ? nil : .init(message: "connection lost: connection closed by the server")
            } catch {
                let ended = drainEvents()
                if case .disconnectedByServer(_, let description)? = error as? SSHTransportError, ended {
                    // `exit` answered with output, EOF, CLOSE and DISCONNECT
                    // in one segment: a normal end — but keep what the server
                    // said (an idle timeout, "cleared by administrator").
                    if !description.isEmpty { notice("the server said: \(description)") }
                    return nil
                }
                if let refusal = Self.hostKeyRefusal(in: error) { return .init(message: refusal, hostKeyRefusal: true) }
                if link.transport.isDiscardingCorruptPacket || isCorruption(error) {
                    return .init(message: "connection lost: corrupted packet from the server")
                }
                return .init(message: "connection lost: \(Self.describe(error))")
            }
        }
        return nil
    }

    /// The keepalive probes' spacing: the first two close together so a
    /// short session is covered, then one a minute.
    struct ProbeSchedule: Sendable {
        var first: Duration
        var second: Duration
        var every: Duration
        static let standard = ProbeSchedule(first: .seconds(1), second: .seconds(14), every: .seconds(60))
    }
#if SHEEPTERM_TESTING
    nonisolated(unsafe) static var probeSchedule = ProbeSchedule.standard
    nonisolated(unsafe) static var writeStallLimit: Duration = .seconds(60)
#else
    static let probeSchedule = ProbeSchedule.standard
    /// Nothing reaching the socket (or the device's window) for this long
    /// while bytes wait = a wedged link.
    static let writeStallLimit: Duration = .seconds(60)
#endif
    /// The longest an idle loop sleeps (the probe interval; a guard, not a
    /// deadline — every real one is computed).
    static let idlePollCapMS: Int32 = 60_000

    /// poll()'s timeout for an idle pass: until just past the next probe's
    /// due time (`probeDue` is strict `>`), at least 1 ms, at most the cap.
    static func idleTimeoutMS(untilProbe remaining: Duration) -> Int32 {
        guard remaining > .zero else { return 1 }
        let (seconds, attoseconds) = remaining.components
        let ms = (Double(seconds) * 1000 + Double(attoseconds) / 1e15).rounded(.up) + 1
        return Int32(min(Double(idlePollCapMS), ms))
    }

    private func isCorruption(_ error: Error) -> Bool {
        if case .packet? = error as? SSHTransportError { return true }
        return false
    }

    /// TCP-level keepalive on the socket. This is the half of liveness that
    /// needs no cooperation from the device and cannot false-positive: the
    /// kernel probes, and a peer that has stopped ACKing at all (cable out,
    /// host rebooted, VPN gone, NAT entry expired) makes the socket fail,
    /// which the io loop reports. Without it macOS leaves an idle TCP
    /// connection alone indefinitely, so the app sat on a socket to a machine
    /// that had been off for an hour.
    ///
    /// 60 s idle, then 6 probes 10 s apart — dead in about two minutes, which
    /// is under the SSH-level deadline on purpose: whichever notices first is
    /// right, and this one is the one that works on gear that ignores global
    /// requests.
    static func enableTCPKeepalive(on fd: Int32) {
        guard fd >= 0 else { return }
        var on: Int32 = 1
        var idle: Int32 = 60
        var interval: Int32 = 10
        var count: Int32 = 6
        let size = socklen_t(MemoryLayout<Int32>.size)
        _ = setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &on, size)
        _ = setsockopt(fd, IPPROTO_TCP, TCP_KEEPALIVE, &idle, size)
        _ = setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &interval, size)
        _ = setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &count, size)
    }
}

/// Reports, while a session is live, the one network death the socket itself
/// cannot see for minutes: the Mac moved to another network (Wi-Fi swapped,
/// cable pulled, the old address's lease gone) and no longer holds the local
/// address the TCP connection was established from. The kernel keeps the old
/// flow "established" — packets leave with a source address no interface owns
/// and are silently dropped — and neither TCP clock ends it quickly: on XNU
/// the keepalive idle timer runs from the last segment RECEIVED, and once the
/// SSH probe (every 60 s) sits un-ACKed the connection is under the
/// retransmit timer, which backs off for many minutes. So it took the third
/// missed SSH probe — 2–3 minutes of frozen screen the user had to press
/// Reconnect on (reported 2026-09-30).
///
/// `NWPathMonitor` is only a signal, and not a complete one: a new DHCP
/// address on the same subnet or a rotated IPv6 temporary address can leave
/// the path looking identical, so no update comes. The I/O loop therefore
/// also asks (`check()`) every few seconds; getifaddrs costs tens of µs.
/// The DECISION (`verdict`) is deliberately narrow — a loss is recorded only
/// when BOTH hold:
///  - the path is `.satisfied` (some network is up) and the local address
///    the connection was established from is on no up interface. No network
///    at all is NOT a loss: lid closed, Wi-Fi toggled, cable re-plugged —
///    the same address usually comes back and TCP rides the gap out. A
///    network that never returns is the keepalive's job (3 missed probes);
///  - and it is still so after a grace (5 s): wake from sleep and DHCP
///    renewals drop the address for a second or three and hand the SAME one
///    back. If it came back, nothing happened.
/// A path update that keeps the address (an AP roam, a VPN stacking a utun
/// on the same en0, a captive portal appearing) is not a proven death — the
/// flow may well still work — and disconnecting on it would be exactly the
/// false positive a liveness check must not have.
///
/// Addresses are compared in binary (`Address`): a dual-stack socket's
/// IPv4-mapped `::ffff:a.b.c.d` is the IPv4 address getifaddrs lists, and a
/// link-local IPv6 address matches only on the same interface — `fe80::x` on
/// awdl0 is not `fe80::x` on en0.
nonisolated final class SessionPathWatcher: @unchecked Sendable {
    /// A local address in comparable form.
    struct Address: Equatable, Sendable, CustomStringConvertible {
        /// 4 bytes (IPv4, including an IPv4-mapped IPv6 address) or 16.
        let bytes: [UInt8]
        /// The interface index of a link-local IPv6 address; 0 otherwise.
        let scope: UInt32

        /// Normalizes: IPv4-mapped IPv6 becomes IPv4; a link-local IPv6
        /// address keeps its scope (taken from the KAME-embedded word in
        /// bytes 2–3 when `scope` is 0 — older BSD getifaddrs output) and
        /// has that word cleared; every other address has scope 0.
        init?(bytes: [UInt8], scope: UInt32 = 0) {
            switch bytes.count {
            case 4:
                self.bytes = bytes
                self.scope = 0
            case 16:
                if bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xff, bytes[11] == 0xff {
                    self.bytes = Array(bytes[12...])
                    self.scope = 0
                } else if bytes[0] == 0xfe, bytes[1] & 0xc0 == 0x80 {
                    var cleared = bytes
                    let embedded = UInt32(bytes[2]) << 8 | UInt32(bytes[3])
                    cleared[2] = 0
                    cleared[3] = 0
                    self.bytes = cleared
                    self.scope = scope != 0 ? scope : embedded
                } else {
                    self.bytes = bytes
                    self.scope = 0
                }
            default:
                return nil
            }
        }

        /// From an AF_INET/AF_INET6 sockaddr; nil for any other family.
        init?(sockaddr sa: UnsafePointer<sockaddr>) {
            switch Int32(sa.pointee.sa_family) {
            case AF_INET:
                let addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                self.init(bytes: withUnsafeBytes(of: addr) { Array($0) })
            case AF_INET6:
                let s6 = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                self.init(bytes: withUnsafeBytes(of: s6.sin6_addr) { Array($0) }, scope: s6.sin6_scope_id)
            default:
                return nil
            }
        }

        /// From dotted IPv4 or IPv6 text (tests, mostly).
        init?(_ text: String, scope: UInt32 = 0) {
            var v4 = in_addr()
            var v6 = in6_addr()
            if inet_pton(AF_INET, text, &v4) == 1 {
                self.init(bytes: withUnsafeBytes(of: v4) { Array($0) })
            } else if inet_pton(AF_INET6, text, &v6) == 1 {
                self.init(bytes: withUnsafeBytes(of: v6) { Array($0) }, scope: scope)
            } else {
                return nil
            }
        }

        var isLinkLocalV6: Bool { bytes.count == 16 && bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80 }

        /// Whether `candidate` (an interface's address) is this address. A
        /// link-local address with no known scope matches on bytes alone —
        /// less precise, never a false "gone".
        func matches(_ candidate: Address) -> Bool {
            bytes == candidate.bytes && (scope == 0 || candidate.scope == scope)
        }

        var description: String {
            var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            let family = bytes.count == 4 ? AF_INET : AF_INET6
            let converted = bytes.withUnsafeBytes {
                inet_ntop(family, $0.baseAddress, &text, socklen_t(INET6_ADDRSTRLEN))
            }
            guard converted != nil else { return "?" }
            let base = SessionPathWatcher.text(text)
            guard scope != 0 else { return base }
            var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE) + 1)
            return if_indextoname(scope, &name) != nil
                ? base + "%" + SessionPathWatcher.text(name) : base + "%\(scope)"
        }
    }

    /// What one look at the network says.
    struct Observation: Equatable, Sendable {
        var pathSatisfied: Bool
        var addressPresent: Bool
    }

    enum Verdict: Equatable { case alive, suspect, lost }

    /// The whole decision, pure. `.suspect` = look again after the grace;
    /// `.lost` only when both looks saw a satisfied path without the address.
    static func verdict(_ first: Observation, afterGrace: Observation?) -> Verdict {
        guard first.pathSatisfied, !first.addressPresent else { return .alive }
        guard let afterGrace else { return .suspect }
        guard afterGrace.pathSatisfied, !afterGrace.addressPresent else { return .alive }
        return .lost
    }

    private struct State {
        var local: Address?
        var wake: Int32 = -1
        /// Written once (under the lock, with the wake write), read by the
        /// I/O loop every pass. Never cleared — the loop exits on it.
        var loss: String?
        /// Set by stop(): nothing may write `wake` after it.
        var stopped = false
        var graceArmed = false
        /// The last path the monitor reported; false until the first one.
        var pathSatisfied = false
    }
    private let state = Mutex(State())
    private let grace: DispatchTimeInterval
    private let addressPresent: @Sendable (Address) -> Bool
    private let pathProbe: (@Sendable () -> Bool)?

    /// `inet_ntop`'s output buffer as Swift text (everything before the NUL).
    private static func text(_ buffer: [CChar]) -> String {
        String(decoding: buffer.prefix(while: { $0 != 0 }).lazy.map { UInt8(bitPattern: $0) },
               as: UTF8.self)
    }
    private let monitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "sheepterm.pathwatch")
    private let hub: Hub

    /// The defaults are the real thing; tests inject a short grace and
    /// scripted probes (`pathSatisfied` overrides the monitor's report), and
    /// a hub of their own with a short period.
    init(grace: DispatchTimeInterval = .seconds(5),
         addressPresent: @escaping @Sendable (Address) -> Bool = { SessionPathWatcher.addressIsStillLocal($0) },
         pathSatisfied: (@Sendable () -> Bool)? = nil,
         hub: Hub = .shared) {
        self.grace = grace
        self.addressPresent = addressPresent
        self.pathProbe = pathSatisfied
        self.hub = hub
    }

    /// The socket's local IPv4/IPv6 address, or nil when there is nothing
    /// comparable (no address yet, or a family we do not read). A nil start
    /// means watching stays off — never a false disconnect.
    static func localAddress(of fd: Int32) -> Address? {
        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let copied = withUnsafeMutableBytes(of: &storage) { raw -> Int32 in
            raw.withMemoryRebound(to: sockaddr.self) { bound in
                getsockname(fd, bound.baseAddress, &length)
            }
        }
        guard copied == 0 else { return nil }
        return withUnsafeBytes(of: storage) { raw -> Address? in
            raw.withMemoryRebound(to: sockaddr.self) { Address(sockaddr: $0.baseAddress!) }
        }
    }

    /// Whether `address` is still assigned to an interface that is up. When
    /// the interface list itself cannot be read the answer is "yes" — a
    /// check that cannot run must not disconnect.
    static func addressIsStillLocal(_ address: Address) -> Bool {
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return true }
        defer { freeifaddrs(ifap) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let ptr = cursor {
            let ifa = ptr.pointee
            cursor = ifa.ifa_next
            // An address on an interface that is down is gone for routing
            // purposes — the packets have no way out either way.
            guard let sa = ifa.ifa_addr, (ifa.ifa_flags & UInt32(IFF_UP)) != 0,
                  var candidate = Address(sockaddr: sa) else { continue }
            // A link-local entry that carries no scope at all belongs to the
            // interface it is listed under.
            if candidate.isLinkLocalV6, candidate.scope == 0,
               let indexed = Address(bytes: candidate.bytes, scope: if_nametoindex(ifa.ifa_name)) {
                candidate = indexed
            }
            if address.matches(candidate) { return true }
        }
        return false
    }

    /// Begins watching. `local` is the snapshot `localAddress(of:)` took at
    /// connect time; `wake` is the worker's self-pipe write end (O_NONBLOCK),
    /// written once when the loss is recorded so the I/O loop's poll returns
    /// immediately — and when the Mac wakes from sleep (`nudge`), with or
    /// without an address to watch: the loop's keepalive clock jumped.
    func start(local: Address?, wake: Int32) {
        state.withLock {
            $0.local = local
            $0.wake = wake
        }
        hub.add(self)
        guard local != nil else { return }
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.state.withLock { $0.pathSatisfied = path.status == .satisfied }
            self.check()
        }
        monitor.start(queue: monitorQueue)
    }

    /// One look, from any thread: the monitor's handler, and the I/O loop
    /// every few seconds (the path can stay identical while the address
    /// changes). A suspicious look arms ONE grace re-check; the verdict is
    /// made there.
    func check() {
        guard let (local, cached) = state.withLock({ s -> (Address, Bool)? in
            guard let local = s.local, !s.stopped, s.loss == nil, !s.graceArmed else { return nil }
            return (local, s.pathSatisfied)
        }) else { return }
        let first = Observation(pathSatisfied: pathProbe?() ?? cached, addressPresent: addressPresent(local))
        guard Self.verdict(first, afterGrace: nil) == .suspect else { return }
        let armed = state.withLock { s -> Bool in
            guard !s.stopped, s.loss == nil, !s.graceArmed else { return false }
            s.graceArmed = true
            return true
        }
        guard armed else { return }
        monitorQueue.asyncAfter(deadline: .now() + grace) { [weak self] in
            self?.graceExpired(first: first)
        }
    }

    private func graceExpired(first: Observation) {
        guard let (local, cached) = state.withLock({ s -> (Address, Bool)? in
            guard let local = s.local, !s.stopped else { return nil }
            return (local, s.pathSatisfied)
        }) else { return }
        let again = Observation(pathSatisfied: pathProbe?() ?? cached, addressPresent: addressPresent(local))
        state.withLock { s in
            s.graceArmed = false
            // The stopped check and the write share one critical section:
            // once stop() has set the flag, no write can still be on its way
            // to a descriptor the worker is about to close (and the system
            // may hand to someone else).
            guard !s.stopped, s.loss == nil, Self.verdict(first, afterGrace: again) == .lost else { return }
            s.loss = "connection lost: the network changed — this Mac no longer holds \(local)"
            var byte: UInt8 = 0
            _ = Darwin.write(s.wake, &byte, 1)
        }
    }

    /// The recorded loss, if any.
    func lostConnection() -> String? { state.withLock { $0.loss } }

    /// One wake byte for the I/O loop (the Mac woke from sleep): its clocks
    /// are read again — a keepalive due during the sleep goes out now, not
    /// when the poll it slept in runs out (poll's timeout does not count
    /// sleep). Never after stop(), same lock as the loss write.
    func nudge() {
        state.withLock { s in
            guard !s.stopped, s.wake >= 0 else { return }
            var byte: UInt8 = 0
            _ = Darwin.write(s.wake, &byte, 1)
        }
    }

    /// After this returns nothing writes `wake` — the caller closes it right
    /// away. `monitor.cancel()` is asynchronous (a handler may still run) and
    /// a grace timer may still fire, so a queue barrier is not enough; both
    /// check `stopped` under the same lock that guards their write.
    func stop() {
        let wasWatching = state.withLock { s -> Bool in
            defer { s.stopped = true }
            return s.local != nil && !s.stopped
        }
        hub.remove(self)
        guard wasWatching else { return }
        monitor.cancel()
    }

    /// The periodic look for every live watcher, on ONE timer for the app
    /// (6.1 (62); was a 5 s clock inside each session's I/O loop, which then
    /// had to wake every second to read it). Each tick runs `check()` on
    /// every watcher — a loss still pokes only its own session — and, when
    /// the Mac slept since the last tick, `nudge()`s them all. The system's
    /// wake notification nudges at once; the tick (uptime-based, so at most
    /// one period after wake) is the fallback that needs no AppKit. The
    /// timer runs only while a watcher is registered.
    final class Hub: @unchecked Sendable {
        static let shared = Hub()

        private let period: DispatchTimeInterval
        private let leeway: DispatchTimeInterval
        private let queue = DispatchQueue(label: "sheepterm.pathwatch.hub")
        private struct Member { weak var watcher: SessionPathWatcher? }
        private struct State {
            var members: [ObjectIdentifier: Member] = [:]
            var timer: DispatchSourceTimer?
            var last: (awake: SuspendingClock.Instant, total: ContinuousClock.Instant)?
            var ticks = 0
        }
        private let state = Mutex(State())

        init(period: DispatchTimeInterval = .seconds(5), leeway: DispatchTimeInterval = .seconds(1),
             observeSystemWake: Bool = true) {
            self.period = period
            self.leeway = leeway
#if canImport(AppKit)
            guard observeSystemWake else { return }
            // Registered on main (the first watcher starts on a worker queue).
            DispatchQueue.main.async { [weak self] in
                NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil,
                                                                  queue: nil) { [weak self] _ in self?.systemDidWake() }
            }
#endif
        }

        /// The Mac slept between two looks: the continuous clock (which
        /// counts sleep) ran ahead of the suspending one by more than a
        /// second.
        static func slept(total: Duration, awake: Duration) -> Bool { total - awake > .seconds(1) }

        func add(_ watcher: SessionPathWatcher) {
            state.withLock { s in
                s.members[ObjectIdentifier(watcher)] = Member(watcher: watcher)
                guard s.timer == nil else { return }
                let timer = DispatchSource.makeTimerSource(queue: queue)
                // The loop's own 5 s clock was read up to a second late; the
                // same slack lets the system coalesce this one.
                timer.schedule(deadline: .now() + period, repeating: period, leeway: leeway)
                timer.setEventHandler { [weak self] in self?.tick() }
                s.last = (SuspendingClock.now, ContinuousClock.now)
                s.timer = timer
                timer.resume()
            }
        }

        func remove(_ watcher: SessionPathWatcher) {
            state.withLock { s in
                s.members[ObjectIdentifier(watcher)] = nil
                s.members = s.members.filter { $0.value.watcher != nil }
                guard s.members.isEmpty, let timer = s.timer else { return }
                timer.cancel()
                s.timer = nil
            }
        }

        /// Ticking at all (tests: off once the last watcher stopped).
        var isTicking: Bool { state.withLock { $0.timer != nil } }
        var ticks: Int { state.withLock { $0.ticks } }

        func systemDidWake() {
            queue.async { [weak self] in self?.live().forEach { $0.nudge() } }
        }

        private func live() -> [SessionPathWatcher] {
            state.withLock { s in s.members.values.compactMap(\.watcher) }
        }

        private func tick() {
            let now = (awake: SuspendingClock.now, total: ContinuousClock.now)
            let slept = state.withLock { s -> Bool in
                defer { s.last = now; s.ticks += 1 }
                guard let last = s.last else { return false }
                return Self.slept(total: last.total.duration(to: now.total), awake: last.awake.duration(to: now.awake))
            }
            for watcher in live() {
                watcher.check()
                if slept { watcher.nudge() }
            }
        }
    }
}

/// One TCP connection carrying one SSHTransport: non-blocking socket I/O,
/// the outbound byte queue, and routing of transport messages to whichever
/// layer is current (userauth, then connection). Used only on the worker's
/// queue.
nonisolated final class SSHLink {
    enum Failure: Error {
        case closedByPeer
        case socket(String)
    }

    /// A jump host's channel, as the wire under a tunnelled link: the inner
    /// transport's bytes go out as CHANNEL_DATA on the bastion connection and
    /// come back as `.data` events for this channel. The bastion link is
    /// owned here and polled through the tunnelled link's `step`.
    final class Tunnel {
        let bastion: SSHLink
        /// The channel ↔ transport adapter (`SheepJump`).
        let adapter: ChannelTunnel
        /// How the bastion is named in messages.
        let label: String

        init(bastion: SSHLink, adapter: ChannelTunnel, label: String) {
            self.bastion = bastion
            self.adapter = adapter
            self.label = label
        }
    }

    /// The socket this link polls: its own, or the bastion's for a tunnel.
    let fd: Int32
    let transport: SSHTransport
    let tunnel: Tunnel?
    /// Where transport `.message` payloads go; by default they park until
    /// a layer takes them (`nextParked`) or `drainMessages` replays them.
    var route: ([UInt8]) throws -> Void = { _ in }
    private(set) var isReady = false
    private var outbound = ByteQueue()
    var hasPendingOutbound: Bool { !outbound.isEmpty }
    /// Bytes the socket has accepted, ever (write-stall accounting). For a
    /// tunnel it is the bastion's socket that counts: that is the one that
    /// can stall.
    var socketBytesWritten: Int { tunnel?.bastion.socketBytesWritten ?? ownSocketBytesWritten }
    private var ownSocketBytesWritten = 0
    /// Everything accepted for sending that the socket has not taken yet:
    /// sealed and queued here or in the transport, or held by it during a
    /// rekey. The worker's back-pressure counts all of it — a large remote
    /// window and a black-holed socket must not buffer a paste unseen. A
    /// tunnel adds what sits in the bastion channel and the bastion link.
    var unsentBytes: Int {
        outbound.count + transport.outgoingByteCount + transport.heldPayloadBytes
            + (tunnel.map { $0.adapter.pendingOutput + $0.bastion.unsentBytes } ?? 0)
    }
    private var closed = false
    private var parked: [[UInt8]] = []
    private var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    static let maxReadsPerStep = 4

    init(fd: Int32, transport: SSHTransport) {
        self.fd = fd
        self.transport = transport
        self.tunnel = nil
        parkMessages()
    }

    init(tunnel: Tunnel, transport: SSHTransport) {
        self.fd = tunnel.bastion.fd
        self.transport = transport
        self.tunnel = tunnel
        parkMessages()
    }

    func parkMessages() {
        route = { [unowned self] in self.parked.append($0) }
    }

    func nextParked() -> [UInt8]? {
        parked.isEmpty ? nil : parked.removeFirst()
    }

    deinit { close() }

    func close() {
        guard !closed else { return }
        closed = true
        if let tunnel {
            // The bastion socket is the bastion link's to close; the channel
            // goes with the connection.
            tunnel.bastion.close()
        } else {
            _ = Darwin.close(fd)
        }
    }

    /// Done with this link but not with the route under it (a legacy retry
    /// over the same bastion): the channel is closed, the bastion stays up.
    /// A direct link has no route to keep and is simply closed.
    func closeKeepingRoute() {
        guard !closed else { return }
        guard let tunnel else { close(); return }
        closed = true
        tunnel.adapter.close()
        try? tunnel.bastion.flush()
    }

    /// Best-effort goodbye: channel close/EOF already queued by the caller,
    /// then SSH_MSG_DISCONNECT, one non-blocking flush, close. For a tunnel
    /// the inner DISCONNECT rides the channel, the channel is closed, and the
    /// bastion gets its own goodbye.
    func shutdown() {
        guard !closed else { return }
        transport.disconnect(reason: .byApplication, description: "")
        try? flush()
        if let tunnel {
            tunnel.adapter.close()
            closed = true
            tunnel.bastion.shutdown()
            return
        }
        close()
    }

    /// Re-delivers messages that arrived before `route` was pointed at the
    /// layer that wants them.
    func drainMessages() throws {
        let pending = parked
        parked.removeAll()
        for payload in pending { try route(payload) }
    }

    private func takeTransportEvents() throws {
        for event in transport.takeEvents() {
            switch event {
            case .ready: isReady = true
            case .keysChanged: break
            case .message(let payload): try route(payload)
            }
        }
    }

    /// Writes as much queued output as the socket takes right now. Through
    /// a tunnel, everything goes into the bastion channel (its window and
    /// the bastion socket decide when it actually leaves).
    func flush() throws {
        transport.drainOutgoing(into: &outbound)
        if let tunnel {
            if !outbound.isEmpty {
                let bytes = Array(outbound.unread)
                do {
                    try tunnel.adapter.write(bytes)
                } catch {
                    throw Failure.socket("tunnel write failed: \(error)")
                }
                outbound.consume(bytes.count)
            }
            try tunnel.bastion.flush()
            return
        }
        while !outbound.isEmpty {
            let n = outbound.unread.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            if n > 0 {
                outbound.consume(n)
                ownSocketBytesWritten += n
            } else if n < 0, errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
                break
            } else {
                throw Failure.socket("write failed: \(String(cString: strerror(errno)))")
            }
        }
    }

    /// Feed bytes that arrived for this transport, routing what they decode
    /// to. Shared by the socket read and the tunnel.
    private func receive(_ bytes: ArraySlice<UInt8>) throws {
        do {
            try transport.receive(bytes)
        } catch {
            // Packets parsed before the failing one (the last output, EOF,
            // CLOSE before a DISCONNECT) still count.
            try? takeTransportEvents()
            throw error
        }
        try takeTransportEvents()
    }

    /// Read what the socket has right now, at most `maxReadsPerStep`
    /// buffers, into this link's transport. Returns true when bytes came.
    func readSocket() throws -> Bool {
        var gotBytes = false
        for _ in 0..<Self.maxReadsPerStep {
            let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n > 0 {
                gotBytes = true
                try receive(buffer[0..<n])
                if n < buffer.count { break }
            } else if n == 0 {
                try takeTransportEvents()
                throw Failure.closedByPeer
            } else if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
                break
            } else {
                throw Failure.socket("read failed: \(String(cString: strerror(errno)))")
            }
        }
        return gotBytes
    }

    /// The tunnel's read: pump the bastion socket into the bastion
    /// transport (whose messages route to the bastion connection), take our
    /// channel's data out of the connection's events, and feed it to the
    /// inner transport. EOF or CLOSE on the channel is the peer hanging up.
    /// What arrived on this link's wire: the socket, or the tunnel it rides.
    func readWire() throws -> Bool {
        try tunnel.map { try readTunnel($0) } ?? readSocket()
    }

    /// Whether the socket at the bottom has bytes of ours waiting to go out.
    var socketWantsOut: Bool { tunnel.map { $0.bastion.socketWantsOut } ?? !outbound.isEmpty }

    /// Bytes for a transport on this route that are already off the socket
    /// but not fed yet — parked in a tunnel's channel, here or in a tunnel
    /// under it. The socket will not say POLLIN for them: a far host that
    /// sent its version line and KEXINIT in the same read as the channel's
    /// OPEN_CONFIRMATION, and then waits for ours, sends nothing more.
    var hasBufferedInbound: Bool { tunnel.map { $0.adapter.hasInbound || $0.bastion.hasBufferedInbound } ?? false }

    private func readTunnel(_ tunnel: Tunnel) throws -> Bool {
        do {
            // The bastion's own wire: its socket, or — a hop behind a hop
            // (6.1 (34)) — the tunnel under it.
            _ = try tunnel.bastion.readWire()
        } catch {
            // A refusal keeps its marker (the worker reads it); anything else
            // from the bastion's socket is named as the bastion's.
            if SSHWorker.hostKeyRefusal(in: error) != nil { throw error }
            throw Failure.socket("jump host \(tunnel.label): \(SSHWorker.describe(error))")
        }
        // Other channels' events (none are expected on a bastion we opened
        // nothing else on) are dropped here.
        _ = tunnel.adapter.absorb(tunnel.adapter.connection.takeEvents())
        var gotBytes = false
        let bytes = tunnel.adapter.takeInbound()
        if !bytes.isEmpty {
            gotBytes = true
            try receive(bytes[...])
        }
        if tunnel.adapter.peerClosed, !tunnel.adapter.hasInbound {
            try takeTransportEvents()
            throw Failure.closedByPeer
        }
        return gotBytes
    }

    /// One pass: flush, wait up to `timeoutMS` for the socket / wake pipe /
    /// `extra` descriptors, read what arrived, feed the transport, route its
    /// messages, flush again. Returns true when bytes came from the server.
    @discardableResult
    func step(timeoutMS: Int32, wake: Int32, extra: [Int32]) throws -> Bool {
        try flush()
        try takeTransportEvents()
        let wantsOut = socketWantsOut
        // Parked bytes are read now, socket or no socket (`hasBufferedInbound`).
        let buffered = hasBufferedInbound
        var fds = [pollfd(fd: fd, events: Int16(POLLIN) | (wantsOut ? Int16(POLLOUT) : 0), revents: 0),
                   pollfd(fd: wake, events: Int16(POLLIN), revents: 0)]
        fds += extra.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
        let ready = poll(&fds, nfds_t(fds.count), buffered ? 0 : timeoutMS)
        if ready < 0 {
            if errno == EINTR { return false }
            throw Failure.socket("poll failed: \(String(cString: strerror(errno)))")
        }
        if Int32(fds[1].revents) & Int32(POLLIN) != 0 {
            // The work it announced is picked up by the caller's next pass.
            var sink = [UInt8](repeating: 0, count: 256)
            _ = sink.withUnsafeMutableBytes { Darwin.read(wake, $0.baseAddress, $0.count) }
        }
        var gotBytes = false
        let revents = Int32(fds[0].revents)
        // HUP/ERR is checked after the read: a hang-up arriving WITH final
        // data must still deliver that data first. At most `maxReadsPerStep`
        // buffers per pass, so a flood cannot keep the caller from typing,
        // resizing, probing or stopping — and its output reaches the
        // terminal as it comes.
        if buffered || revents & Int32(POLLIN | POLLHUP | POLLERR) != 0 {
            gotBytes = try readWire()
        }
        if revents & Int32(POLLNVAL) != 0 { throw Failure.socket("socket closed") }
        try flush()
        return gotBytes
    }
}
