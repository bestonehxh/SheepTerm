import AppKit
import Combine
import SheepVTRender
import SheepJump
import SwiftUI
import UniformTypeIdentifiers
import WebKit

extension Notification.Name {
    /// A `.sheeptermbackup` has just been applied: every piece of state that
    /// is seeded from UserDefaults ONCE — the sidebar's fold state is the only
    /// one today — has to read itself again, before the stores reload and the
    /// one-writer persists start writing back over the restored keys.
    static let sheepTermConfigurationRestored = Notification.Name("SheepTermConfigurationRestored")
}

@MainActor
final class SessionTab: ObservableObject, Identifiable {
    enum Content {
        case local(LocalTerminalController)
        case ssh(SSHTerminalController)
        case serial(SerialTerminalController)
        /// A web page (ConnectionKind.web) — no terminal, no worker, no log.
        case web(WebTabController)
        /// A Files tab (SFTP / SCP / FTP / TFTP) — no terminal, no log.
        case files(FilesTabController)
        /// A Ping tab (6.0 (2)) — no terminal, no log file.
        case ping(PingTabController)
        /// A Remote Desktop tab (RDP, VNC) — a screen; no terminal, no log.
        case desktop(DesktopTabController)
    }

    let id = UUID()
    let content: Content
    @Published var title: String
    @Published var statusInfo: String?
    /// A live SSH session's port forwards (status bar ⇄ menu); empty when
    /// it has none or is not connected.
    @Published var forwards: [ForwardState] = []
    /// A web tab's site icon (`WebFavicon`); nil = the globe.
    @Published var favicon: NSImage?
    @Published var highlightEnabled = false {
        didSet {
            switch content {
            case .ssh(let controller): controller.setHighlightEnabled(highlightEnabled)
            case .serial(let controller): controller.setHighlightEnabled(highlightEnabled)
            case .local, .web, .files, .ping, .desktop: return
            }
            // The default for the NEXT tab follows whichever toggle was used
            // last — ⇧⌘H or the tab's context menu (the status-bar sheep was
            // a third until 5.0 (41); once one of them did not write it).
            UserDefaults.standard.set(highlightEnabled, forKey: "highlightDefault")
        }
    }
    /// Highlight rule pack for this tab. Starts from the host and can be
    /// switched live (View menu, status bar) for a console you turn out to be
    /// on a different box than you thought — a serial cable does not announce
    /// its vendor, and neither does a jump host.
    @Published var highlightVendor: Vendor = .auto {
        didSet {
            switch content {
            case .ssh(let controller): controller.adoptVendor(highlightVendor)
            case .serial(let controller): controller.adoptVendor(highlightVendor)
            case .local, .web, .files, .ping, .desktop: break
            }
        }
    }
    /// True once the family is the user's own pick (menu / status bar) or a
    /// saved host's explicit `vendor`. Passive stream detection is disabled
    /// while this is set — even for an explicit `.auto` — so a deliberate
    /// choice is never silently overridden. The auto-detect path leaves it
    /// false, so a later manual pick still wins.
    var vendorManuallyChosen = false
    var wasConnected = false
    var autoReconnectAttempts = 0
    /// Dropped, and an automatic reconnect is on its way (`scheduleAutoReconnect`).
    var reconnectPending = false
    /// Brought back at launch (Reopen Last Tabs): not dialled yet, its card
    /// shows Connect. A reconnect replaces the tab, so this is never cleared.
    var awaitsConnect = false
    /// Guards the recent-host entry to exactly one write per connect:
    /// password auth notes it via rememberSessionPassword, key-only SSH
    /// and serial note it on the first success status.
    var didNoteRecent = false
    /// Serial (5.0 (39)): the speed the recent was noted at. A speed picked
    /// in the tab moves the recent to it — the one that came up as garbage
    /// is not worth a row.
    var notedSerialBaud: Int?
    /// 5.0 (1): the name the device's prompt gave a session that was called
    /// after its cable / bare address (`PromptName`). `title` already reads
    /// `Core-SW (cu.usbserial-1420)`; a reconnect carries this to the successor.
    var promptName: String?

    init(content: Content, title: String) {
        self.content = content
        self.title = title
    }
}

struct QuickConnectRequest: Identifiable {
    let id = UUID()
    let kind: ConnectionKind
    /// The sidebar's ≡ → Add Host…: the same form, but it SAVES one host to
    /// a group and opens nothing.
    var addOnly = false
    /// "Save as Host…" on a web tab: the Add Host form starts on Web with
    /// these (name, URL).
    var webPrefill: (name: String, url: String)? = nil
    /// A group's context menu → Add Host…: the group it starts in.
    var groupName: String? = nil
    /// Recent → Save as Host… on an SSH recent: the form starts with it.
    var sshPrefill: Host? = nil
    /// ＋ ▸ New Jump Server… (6.1): the form starts on Jump.
    var jumpServer = false
    /// Reaches ▸ New Host… (6.0 (28)): the new host goes through this Jump Server.
    var jumpVia: UUID? = nil
}

/// One showing of the "Add Hosts…" sheet. `groupID` is the group it was
/// opened FROM (a group's context menu), which the sheet preselects; nil when
/// it came from the View menu or the sidebar button and the user picks.
/// Identifiable so `.sheet(item:)` re-presents it — a Bool flag cannot
/// distinguish two openings and would keep the first one's group.
struct AddHostsRequest: Identifiable {
    let id = UUID()
    let groupID: UUID?
    /// Import ▸ Hosts File… (6.0 (57)): the file panel opens with the sheet.
    var importFile = false
    /// Scratch renders only (SHEEPTERM_DEBUG_WORKSPACE_PNG): rows pasted in on open.
    var debugPaste: String? = nil
    /// DEBUG renders (What's New, 6.1 (60)): this file imported on open,
    /// through the same path as Import….
    var debugImport: URL? = nil
}

/// One showing of the "Set Credential for Group…" sheet, for the group it was
/// opened from. Same reason as `AddHostsRequest` for being Identifiable.
struct GroupCredentialRequest: Identifiable {
    let id = UUID()
    let groupID: UUID
}

/// Share Link sheets (ShareLinkSheets.swift). `groupID` is the group being shared; `link` is a pasted or opened link to import.
struct ShareLinkRequest: Identifiable {
    let id = UUID()
    let groupID: UUID
}

struct ImportLinkRequest: Identifiable {
    let id = UUID()
    let link: String?
}

/// Read once. `ProcessInfo.environment` builds a fresh dictionary on every
/// access, and a tracer that is off should cost a boolean.
private let uiTraceEnabled = ProcessInfo.processInfo.environment["SHEEPTERM_CLICKLOG"] == "1"

/// Shared UI tracer, off unless `SHEEPTERM_CLICKLOG=1`. Added after two wrong
/// guesses about a click-timing bug: measuring beats reasoning about AppKit.
@MainActor
func uiTrace(_ what: @autoclosure () -> String) {
    guard uiTraceEnabled else { return }
    FileHandle.standardError.write("[ui \(String(format: "%.3f", ProcessInfo.processInfo.systemUptime))] \(what())\n".data(using: .utf8)!)
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published var tabs: [SessionTab] = [] {
        // A tab opening that cable's port another way (sidebar, Quick
        // Connect) takes the console card away at once (review 5.0 (29)).
        didSet { if serialCard.card != nil { serialCardEvent(.tabsChanged(openPaths: openSerialPaths)) } }
    }
    /// The session that has the keyboard. Its workspace is the selected tab.
    @Published var selectedID: UUID? {
        didSet {
            if let id = selectedID { book.focus(id) }
            // Another tab selected any way (⌘1–9, a new session, a close, Home):
            // the ⌘-clicked chips are let go (Fable round 14) — not a pane
            // focused, closed or reconnected within the same tab (rounds 15,
            // 16: the tab is remembered, not read back from a book that may
            // have lost the old session already).
            if chipPick.note(selectedWorkspace?.id), !chipSelection.isEmpty { chipSelection = [] }
        }
    }
    /// The tab `selectedID` was in when it last changed.
    private var chipPick = ChipPick()
    /// `OptimizationPlan.settlePins` on every defaults change (6.1 (12)).
    private var pinSettler: NSObjectProtocol?
    /// Split panes (4.2 (7)): which sessions share a tab and how they are
    /// laid out. `tabs` stays the flat list of sessions; this is the tab
    /// strip's view of them.
    @Published var book = WorkspaceBook()
    var workspaces: [WorkspaceState] { book.workspaces }
    var selectedWorkspace: WorkspaceState? { selectedID.flatMap { book.workspace(containing: $0) } }
    /// The top bar's Home (6.0 (40)): nothing selected = Home where the
    /// terminal goes; every tab stays open, and a click on one goes back.
    func showHome() { selectedID = nil }
    var isShowingHome: Bool { selectedWorkspace == nil }
    /// Where the next session goes; consumed by `attach`. Set by the split
    /// actions and by `reconnect` right before they open a session.
    private var pendingPlacement: PanePlacement = .newTab

    /// Every new session comes through here: into `tabs` and into a tab.
    /// Returns whether the new session should be selected: always, except a
    /// reconnect of a pane that was NOT selected — an auto-reconnect in a
    /// background tab used to make that tab's focused pane the reconnected
    /// one for good (review finding).
    @discardableResult
    private func attach(_ tab: SessionTab) -> Bool {
        self.tabs.append(tab)
        var select = true
        if case .replacing(let old) = pendingPlacement { select = selectedID == old }
        book.attach(tab.id, pendingPlacement)
        pendingPlacement = .newTab
        // With several panes visible, the Safe Paste sheet must say which
        // session it is about: name AND address (the user's call — the
        // dialog stays centred in the window, so the label is what tells
        // the panes apart).
        terminalHost(ofSession: tab.id)?.sessionLabel = Self.sessionLabel(for: tab)
        return select
    }

    func tab(id: UUID) -> SessionTab? { tabs.first { $0.id == id } }

    /// "Core-SW (10.199.197.2)" — the name alone is not enough when the host
    /// was saved by IP or two hosts share a name; the address alone is not
    /// enough when it was saved by name. Serial: the device path.
    static func sessionLabel(for tab: SessionTab) -> String {
        // A prompt-named title already carries the cable / address.
        if tab.promptName != nil { return tab.title }
        switch tab.content {
        case .local, .web, .files, .ping, .desktop:
            return tab.title
        case .ssh(let controller):
            let address = controller.host.address
            return address.isEmpty || address == tab.title ? tab.title : "\(tab.title) (\(address))"
        case .serial(let controller):
            let path = controller.host.address
            return path.isEmpty || path == tab.title ? tab.title : "\(tab.title) (\(path))"
        }
    }

    /// 5.0 (1): a session called after its cable / bare address takes the
    /// name its device's prompt showed — `Core-SW (cu.usbserial-1420)`. The
    /// controller renames the open log itself; this is the tab's half.
    func adoptPromptName(_ name: String?, original: String, for tab: SessionTab) {
        guard let name else { return }
        tab.promptName = name
        tab.title = PromptName.title(learned: name, original: original)
        terminalHost(ofSession: tab.id)?.sessionLabel = Self.sessionLabel(for: tab)
    }

    /// The Safe Paste owner / terminal view of a session, by id.
    func terminalHost(ofSession id: UUID) -> SessionTerminalHost? {
        tab(id: id).flatMap { terminalHost(of: $0) }
    }

    /// What a pane shows for a session: its terminal, or its web page.
    func paneContent(ofSession id: UUID) -> PaneContent? {
        guard let tab = tab(id: id) else { return nil }
        if case .web(let controller) = tab.content { return controller }
        if case .files(let controller) = tab.content { return controller }
        if case .ping(let controller) = tab.content { return controller }
        if case .desktop(let controller) = tab.content { return controller }
        return terminalHost(of: tab)
    }
    // Launch clean like Terminal.app — the sidebar opens with ⌘0 or the
    // toolbar button when needed — unless Settings ▸ Show Sidebar at Launch.
    @Published var sidebarShown = SidebarLaunch.shown(stored: UserDefaults.standard.object(forKey: SidebarLaunch.key)) {
        didSet { if sidebarShown != oldValue { sidebarRepair.changed() } }
    }
    /// The window is looked at after each change of it (6.2 (52)).
    private(set) lazy var sidebarRepair = SidebarRepair(self)
    // Persisted by the resize handle's drag .onEnded — writing UserDefaults
    // in a didSet here would hit disk on every drag frame.
    @Published var sidebarWidth: CGFloat = {
        SidebarWidth.own(stored: UserDefaults.standard.double(forKey: "sidebarWidth"))
    }()
    /// The least width the tree shown asks for (`SidebarWidth.floor`); the
    /// resize handle stops there.
    @Published var sidebarFloor = SidebarWidth.range.lowerBound
    @Published var quickConnect: QuickConnectRequest?
    @Published var showCredentials = false
    /// ＋ / File → Open File… (`FileTransferSheet`).
    @Published var showFileTransfer = false
    /// File ▸ Transfer Log… / the File Server popover (`TransferLogView`).
    @Published var showTransferLog = false
    /// What's New (`WhatsNewPlan`): what the window shows — everything from
    /// Help, what this upgrade brought on launch (6.1 (64)).
    @Published var whatsNewSelection = WhatsNewPlan.everything
    func openWhatsNew(_ selection: WhatsNewPlan.Selection = WhatsNewPlan.everything) {
        whatsNewSelection = selection
        showWhatsNew = true
    }
    @Published var showWhatsNew = false {
        // Closing What's New: the Home-first question, if it is due (6.1 (4)).
        // A run-loop turn later: the sheet closes first (Fable round 19).
        didSet { if oldValue && !showWhatsNew { DispatchQueue.main.async { [weak self] in self?.askHomeFirstIfDue() } } }
    }

    /// `usedBefore` as this launch found it, before anything here wrote a
    /// key (What's New tells a new Mac from an updater by it, 6.1 (64)).
    private(set) var usedBeforeAtLaunch = false

    /// A Mac that ran an earlier build: anything saved by it. A new Mac has
    /// none of these on its first launch.
    static func usedBefore(_ d: UserDefaults) -> Bool {
        d.object(forKey: WhatsNewPlan.seenKey) != nil || d.object(forKey: WhatsNewPlan.lastRunKey) != nil || OptimizationPlan.touched(d)
            || FileManager.default.fileExists(atPath: BackupManager.baseDirectory.appendingPathComponent("hosts.json").path)
    }

    /// The updater's one question (6.1 (4), the owner): Home first? Either
    /// answer is final here; Optimize ▸ At Launch changes it any time.
    func askHomeFirstIfDue(_ d: UserDefaults = .standard) {
        guard OptimizationPlan.needsHomeFirstAsk(d) else { return }
        let alert = SheepAlert()
        alert.messageText = String(localized: "Start on Home?")
        alert.informativeText = String(localized: "Home shows your hosts as tiles when SheepTerm opens. You can change this any time in Optimize ▸ At Launch.")
        alert.addButton(withTitle: String(localized: "Use Home"))
        alert.addButton(withTitle: String(localized: "Not Now"))
        let home = alert.sheepStyled().runModal() == .alertFirstButtonReturn
        OptimizationPlan.answerHomeFirst(d, home: home)
        objectWillChange.send()
    }
    /// The ways to add a host (6.1): shown once on a Mac with none (no longer in Help, 6.1 (2)).
    @Published var showAddingHosts = false
    /// File → Known Hosts… (and the HOST KEY CHANGED offer, pre-filtered).
    @Published var knownHostsRequest: KnownHostsRequest?
    /// File → Search Logs… (4.2 (4)).
    @Published var showLogSearch = false
    /// View → Network Info… (5.0 (17)).
    @Published var showNetworkInfo = false
    /// Snippets → Edit Snippets… / Broadcast to Tabs… (4.2 (4)).
    @Published var showSnippets = false
    /// ⇧⌘S: the picker for the current tab.
    @Published var snippetPick: SnippetPickRequest?
    /// Command History ▸ Save as Snippet: the line Edit Snippets opens with.
    var snippetDraft: String?
    /// What a picker's sheet does once it is gone (`onDismiss`): a sheet asked
    /// for while another is still closing may never appear.
    var afterSheet: (() -> Void)?
    func runAfterSheet() {
        let work = afterSheet
        afterSheet = nil
        work?()
    }
    @Published var showBroadcast = false
    /// Command history picker (⌘Y) and the snippet-variables form; each is a
    /// sheet presented by ContentView.
    @Published var historyRequest: HistoryRequest?
    @Published var snippetVariables: SnippetVariablesRequest?
    /// An imported group as a new top-level group, in the workspace being
    /// shown (in General it would vanish from the sidebar as it arrives).
    func importAsNewGroup(_ group: HostGroup) {
        let roots = Set(GroupTree.children(of: nil, in: store.groups).map(\.id))
        _ = store.applyImport(group, action: .createNew, replace: [:])
        WorkspaceDefaults.adoptNewRoots(since: roots, groups: store.groups)
    }

    @Published var showReorderGroups = false
    /// ≡ ▸ Recently Deleted… (`RecentlyDeletedSheet`).
    @Published var showRecentlyDeleted = false
    /// Hosts ▸ New Group… / the sidebar's menus: the name prompt (SidebarView).
    @Published var showNewGroup = false
    /// Hosts ▸ New Group / Home's New Group (6.0 (41)): the prompt lives on
    /// the sidebar (it reports into it), so a hidden sidebar is shown first —
    /// setting the flag alone with the sidebar away did nothing.
    /// A subgroup prompt for `parent` (Home's group ＋, 6.0 (43)): like New
    /// Group, it lives on the sidebar, so a hidden sidebar is shown first.
    @Published var newSubgroupTarget: HostGroup?
    func requestNewSubgroup(in parent: HostGroup) {
        if !sidebarShown { withAnimation(Self.sidebarAnimation) { sidebarShown = true } }
        DispatchQueue.main.async { [weak self] in self?.newSubgroupTarget = parent }
    }

    func requestNewGroup() {
        if !sidebarShown { withAnimation(Self.sidebarAnimation) { sidebarShown = true } }
        DispatchQueue.main.async { [weak self] in self?.showNewGroup = true }
    }
    /// Right-click a group ▸ Group Icon… (6.1).
    @Published var groupIconTarget: HostGroup?
    /// The sheets the sidebar has up right now — set by `SidebarView` from
    /// its own bindings, read by every path that hides it (`SheetGate`).
    @Published var sidebarSheets: Set<SheetGate.SidebarSheet> = []
    var sidebarMayHide: Bool { SheetGate.sidebarMayHide(sidebarSheets: sidebarSheets) }
    @Published var addHostsRequest: AddHostsRequest?
    @Published var groupCredentialRequest: GroupCredentialRequest?
    @Published var shareLinkRequest: ShareLinkRequest?
    @Published var importLinkRequest: ImportLinkRequest?
    @Published var showSharedLinks = false
    @Published var sessionLogging: Bool {
        didSet {
            UserDefaults.standard.set(sessionLogging, forKey: "logSessions")
        }
    }
    @Published var autoReconnect = true {
        didSet { UserDefaults.standard.set(autoReconnect, forKey: "autoReconnect") }
    }
    /// View → Auto-page: answer a device's `--More--` with a space so a long
    /// `show` runs to the end by itself. Read by the SSH/serial controllers on
    /// every drained chunk (`PagerDetector`). OFF by default (the user's
    /// call, 4.2 (6)): the app sends nothing on its own unless asked to. A
    /// paced Safe Paste run the user started answers the pager regardless
    /// (6.0 (14)), only while it runs.
    @Published var autoPage = false {
        didSet { UserDefaults.standard.set(autoPage, forKey: "autoPage") }
    }

    /// Edit → Danger Command Guard (5.0 (22), `CommandGuard`): a
    /// reload / erase / factory reset in an SSH or serial tab waits for the
    /// user's Send. ON by default — it never sends anything, it only holds.
    @Published var confirmDangerousCommands = true {
        didSet {
            UserDefaults.standard.set(confirmDangerousCommands, forKey: "confirmDangerousCommands")
            guard !confirmDangerousCommands else { return }
            for tab in tabs {
                switch tab.content {
                case .ssh(let controller): controller.terminalHost.cancelCommandGuard(turnedOff: true)
                case .serial(let controller): controller.terminalHost.cancelCommandGuard(turnedOff: true)
                case .local, .web, .files, .ping, .desktop: break
                }
            }
        }
    }

    @Published var safePasteEnabled = true {
        didSet {
            UserDefaults.standard.set(safePasteEnabled, forKey: "safePasteEnabled")
            guard !safePasteEnabled else { return }
            for tab in tabs {
                switch tab.content {
                case .ssh(let controller):
                    controller.terminalHost.cancelSafePaste(reason: .stopped)
                case .serial(let controller):
                    controller.terminalHost.cancelSafePaste(reason: .stopped)
                case .local, .web, .files, .ping, .desktop:
                    break
                }
            }
        }
    }
    @Published var showStatusBar = true {
        didSet { UserDefaults.standard.set(showStatusBar, forKey: "showStatusBar") }
    }
    @Published var statusShowSession = true {
        didSet { UserDefaults.standard.set(statusShowSession, forKey: "statusShowSession") }
    }
    @Published var statusShowHints = true {
        didSet { UserDefaults.standard.set(statusShowHints, forKey: "statusShowHints") }
    }
    @Published var statusShowIP = true {
        didSet { UserDefaults.standard.set(statusShowIP, forKey: "statusShowIP") }
    }
    @Published var statusShowClock = true {
        didSet { UserDefaults.standard.set(statusShowClock, forKey: "statusShowClock") }
    }
    /// The File Server glyph in the bottom bar. Off: it shows only while a
    /// server runs or its popover is open (opened from ＋ → File Server…),
    /// and goes away by itself once every server is off.
    @Published var statusShowFileServer = true {
        didSet { UserDefaults.standard.set(statusShowFileServer, forKey: "statusShowFileServer") }
    }
    /// View ▸ Bottom Bar Items ▸ Transfer Progress (default on): the strip
    /// that takes the bottom bar while the File Server moves files.
    @Published var statusShowTransfers = true {
        didSet { UserDefaults.standard.set(statusShowTransfers, forKey: "statusShowTransfers") }
    }
    /// Mirrors FileServerModel (running or popover open) so the bar can
    /// show the glyph without observing every transfer tick.
    @Published var fileServerActive = false
    /// A File Server transfer is moving (or just ended): the bottom bar shows
    /// the transfer strip in place of its items, even when it is hidden.
    @Published var fileTransferShown = false
    /// How the bar's left edge shows the connection state: wool puffs (the
    /// default), a packet, the sheep, or nothing (5.0 (60)).
    @Published var statusConnectionStyle: ConnectionIndicator = .wool {
        didSet { UserDefaults.standard.set(statusConnectionStyle.rawValue, forKey: ConnectionIndicator.storageKey) }
    }
    @Published var terminalTheme = TerminalPalette.automaticID {
        didSet {
            UserDefaults.standard.set(terminalTheme, forKey: "terminalTheme")
            reapplyTerminalTheme()
        }
    }
    /// Settings ▸ General ▸ Appearance (6.2 (10)).
    @Published var appAppearance = AppAppearance.dark {
        didSet {
            guard appAppearance != oldValue else { return }
            UserDefaults.standard.set(appAppearance.rawValue, forKey: AppAppearance.key)
            applyAppearance()
        }
    }
    /// Watches the system's light/dark for Appearance ▸ System.
    private var systemAppearanceObserver: NSKeyValueObservation?

    /// NSApp's appearance from the setting, then everything drawn from a
    /// colour value rather than an appearance-aware colour: the terminal
    /// theme (Automatic follows the app) and the highlight colours.
    func applyAppearance() {
        switch appAppearance {
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .system: NSApp.appearance = nil
        }
        if systemAppearanceObserver == nil {
            // effectiveAppearance changes when the setting does AND, on
            // System, when the Mac flips between light and dark.
            systemAppearanceObserver = NSApp.observe(\.effectiveAppearance, options: [.new]) { _, _ in
                Task { @MainActor in AppModel.shared.appearanceDidChange() }
            }
        }
        appearanceDidChange()
    }

    /// The light/dark the app shows now changed (or may have).
    private func appearanceDidChange() {
        let dark = Theme.appIsDark
        guard dark != lastAppliedDark else { return }
        lastAppliedDark = dark
        reapplyTerminalTheme()
    }
    private var lastAppliedDark: Bool?

    // Terminal font — see Theme.swift for why these exist. Each setter writes
    // the default Theme.terminalFont reads and pushes the result to every tab.
    @Published var terminalFontFamily: String = Theme.systemFontFamily {
        didSet {
            UserDefaults.standard.set(terminalFontFamily, forKey: Theme.fontFamilyKey)
            reapplyTerminalTheme()
        }
    }
    @Published var terminalFontSize: Double = Theme.defaultFontSize {
        didSet {
            let clamped = Theme.clampFontSize(terminalFontSize)
            if clamped != terminalFontSize { terminalFontSize = clamped; return }
            UserDefaults.standard.set(terminalFontSize, forKey: Theme.fontSizeKey)
            reapplyTerminalTheme()
        }
    }
    @Published var terminalFontWeight: Theme.TerminalFontWeight = Theme.defaultFontWeight {
        didSet {
            UserDefaults.standard.set(terminalFontWeight.rawValue, forKey: Theme.fontWeightKey)
            reapplyTerminalTheme()
        }
    }
    @Published var terminalFontSmoothing: Bool = Theme.defaultFontSmoothing {
        didSet {
            UserDefaults.standard.set(terminalFontSmoothing, forKey: Theme.fontSmoothingKey)
            reapplyTerminalTheme()
        }
    }

    /// View → Terminal Font → Bigger / Smaller (⌘+ / ⌘−), like Terminal.app.
    func stepTerminalFontSize(_ delta: Double) {
        terminalFontSize = Theme.clampFontSize(terminalFontSize + delta)
    }

    /// View → Bigger / Smaller / Default Size: on a web tab the PAGE zooms
    /// (Safari's steps, remembered per site); anywhere else the terminal font.
    func stepSize(_ delta: Int) {
        if let web = selectedWebController {
            web.zoom(delta)
        } else if delta == 0 {
            terminalFontSize = Theme.defaultFontSize
        } else {
            stepTerminalFontSize(Double(delta))
        }
    }

    /// Pushes the current theme AND font (Settings → Terminal) onto every
    /// open terminal. A font change makes the view re-measure its cells and
    /// resize the grid, which reaches the remote end through the existing
    /// sizeChanged path — nothing else to do here.
    func reapplyTerminalTheme() {
        Highlighter.setTerminalBackground(Theme.currentTerminalTheme.background)
        for tab in tabs {
            switch tab.content {
            case .local(let controller): Theme.apply(to: controller.terminalView)
            case .ssh(let controller): Theme.apply(to: controller.terminalView)
            case .serial(let controller): Theme.apply(to: controller.terminalView)
            case .web, .files, .ping, .desktop: break
            }
        }
        NotificationCenter.default.post(name: Theme.terminalThemeDidChange, object: nil)
    }

    let store = HostStore()
    let credentialStore = CredentialStore()
    /// Snippets (4.2 (4)): saved commands behind the Snippets menu.
    let snippetStore = SnippetStore()
    /// Per-host command history (5.0 (1)); history.json, not in Backup.
    let historyStore = CommandHistoryStore()
    private var dataWarningSubscriptions = Set<AnyCancellable>()
    /// Session-lifetime memory of passwords that worked (keyed
    /// user@host:port) so reconnects don't ask again. Never written to disk.
    private var passwordCache: [String: String] = [:]

    private init() {
        // Our tab strip replaces native window tabbing entirely.
        NSWindow.allowsAutomaticWindowTabbing = false
        // Suppress the macOS input-source switch panel for this app: the
        // terminal view can't anchor the small caret badge, so the system
        // would show the big centered language panel on every switch. The
        // menu-bar input icon still shows the current language.
        UserDefaults.standard.set(false, forKey: "TSMLanguageIndicatorEnabled")
        sessionLogging = UserDefaults.standard.object(forKey: "logSessions") as? Bool ?? true
        autoReconnect = UserDefaults.standard.object(forKey: "autoReconnect") as? Bool ?? true
        safePasteEnabled = UserDefaults.standard.object(forKey: "safePasteEnabled") as? Bool ?? true
        confirmDangerousCommands = UserDefaults.standard.object(forKey: "confirmDangerousCommands") as? Bool ?? true
        autoPage = UserDefaults.standard.object(forKey: "autoPage") as? Bool ?? false
        // Settings ▸ General ▸ Appearance (6.2 (10)): Dark (the default, as
        // every build before), Light or System. Set on NSApp only: every
        // window, panel and glass view inherits from it, so a change reaches
        // all of them at once.
        appAppearance = AppAppearance.stored(UserDefaults.standard.string(forKey: AppAppearance.key))
        applyAppearance()
        terminalTheme = UserDefaults.standard.string(forKey: "terminalTheme") ?? TerminalPalette.automaticID
        terminalFontFamily = Theme.terminalFontFamily
        terminalFontSize = Double(Theme.terminalFontSize)
        terminalFontWeight = Theme.terminalFontWeight
        terminalFontSmoothing = Theme.terminalFontSmoothing
        showStatusBar = UserDefaults.standard.object(forKey: "showStatusBar") as? Bool ?? true
        // An updater keeps what it had where it never chose (6.1 (4)): pinned
        // BEFORE the bottom bar and the launch tab are read.
        usedBeforeAtLaunch = Self.usedBefore(.standard)
        OptimizationPlan.pinLaunchTabIfUpdating(.standard, usedBefore: usedBeforeAtLaunch)
        // A pinned value is unpinned the moment it changes (6.1 (12)) — on every
        // write, not Sync's debounced read, so on-then-off quickly still counts.
        pinSettler = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: nil) { _ in
            OptimizationPlan.settlePins(.standard)
        }
        // Session text (device IP + username), shortcut hints and This-Mac IP:
        // a new Mac starts as the app ships, `OptimizationPlan.Settings()` —
        // shown, as in Minimal (the owner, 6.1 (3); they started hidden before,
        // and a new Mac read as Custom — Fable round 13).
        statusShowSession = UserDefaults.standard.object(forKey: "statusShowSession") as? Bool ?? OptimizationPlan.Settings().statusShowSession
        statusShowHints = UserDefaults.standard.object(forKey: "statusShowHints") as? Bool ?? OptimizationPlan.Settings().statusShowHints
        statusShowIP = UserDefaults.standard.object(forKey: "statusShowIP") as? Bool ?? OptimizationPlan.Settings().statusShowIP
        statusShowClock = UserDefaults.standard.object(forKey: "statusShowClock") as? Bool ?? true
        statusShowFileServer = UserDefaults.standard.object(forKey: "statusShowFileServer") as? Bool ?? true
        statusShowTransfers = UserDefaults.standard.object(forKey: "statusShowTransfers") as? Bool ?? true
        statusConnectionStyle = ConnectionIndicator.stored(UserDefaults.standard.string(forKey: ConnectionIndicator.storageKey),
                                                           legacySheepShown: UserDefaults.standard.object(forKey: "statusShowSheep") as? Bool)
        // Launched from Finder the cwd is "/"; start shells at home like Terminal.app.
        FileManager.default.changeCurrentDirectoryPath(NSHomeDirectory())
        // hosts.json / recents.json unreadable at launch: the file is kept as
        // .corrupt-<timestamp> and writes are held until the next edit — and
        // for two releases nothing SAID so (`dataLoadWarning` had no reader;
        // ARCHITECTURE claimed it was shown). Every group vanishing with no
        // dialog is indistinguishable from data loss. Deferred off `init` for
        // the reason `CredentialStore` defers its own.
        // Observed, not read once: the warning is also set at SAVE time, when
        // a merge finds the file changed underneath us and unreadable
        // (`quarantineUnreadable`), and after a restore's `reloadFromDisk`.
        // A one-shot read at launch left those two with no audience.
        store.$dataLoadWarning
            .compactMap { $0 }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { warning in
                let alert = SheepAlert()
                alert.alertStyle = .warning
                alert.messageText = String(localized: "Saved hosts could not be read")
                alert.informativeText = warning
                alert.addButton(withTitle: String(localized: "OK"))
                alert.sheepStyled().runModal()
            }
            .store(in: &dataWarningSubscriptions)
        purgeTeamShareLeftovers()
        // The highlight rules and their colours are fixed built-in constants
        // now. Compile the per-vendor packs once, here — there is no Settings
        // UI left to recompile them, so nothing ever calls this again.
        Highlighter.installDefaults()
        ConnectionCardView.watchTyping()
        ConnectionCardView.paneInFront = { [weak self] in self.flatMap { $0.selectedID.flatMap($0.paneContent(ofSession:))?.paneView } }
        FileServerEngines.install()
        // Settings ▸ Optimization ▸ At Launch (6.1): a terminal tab, or Home
        // (the board shown while no tab is open). Home on a new Mac; an
        // updater keeps its terminal until it answers (6.1 (4)).
        // Reopen Last Tabs (6.1 (35), off unless turned on) comes first:
        // with tabs brought back, neither Home nor a fresh terminal is added.
        //
        // The restore runs one turn AFTER init (6.1 (52)): a restored web
        // pane's controller reads `AppModel.shared`, and inside this
        // initializer that is `shared` initialising itself a second time —
        // a trap at every launch until open-tabs.json was deleted by hand.
        // Until it has run, a quit keeps open-tabs.json (`launchRestorePending`).
        if UserDefaults.standard.bool(forKey: TabRestore.settingKey) {
            launchRestorePending = true
            DispatchQueue.main.async { [self] in
                launchRestorePending = false
                if !restoreTabs(), tabs.isEmpty, OptimizationPlan.launchTab(.standard) != .home { newLocalTab() }
            }
        } else if OptimizationPlan.launchTab(.standard) != .home {
            newLocalTab()
        }
        #if DEBUG
        // SHEEPTERM_DEBUG_RESTORE_DUMP=<path>: what the launch brought back,
        // read out of the live tabs two seconds in — "<waiting> <running pings>"
        // on the first line, then the tabs as `open-tabs.json` would hold
        // them. Scratch runs only.
        if let path = ProcessInfo.processInfo.environment["SHEEPTERM_DEBUG_RESTORE_DUMP"], PasswordVault.usesMemoryKeychain {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self else { return }
                let pinging = self.tabs.reduce(0) { count, tab in
                    if case .ping(let controller) = tab.content { return count + controller.rows.filter(\.isRunning).count }
                    return count
                }
                let saved = TabRestore.snapshot(self.book.workspaces, selected: self.selectedID, pane: self.restorePane)
                let head = "\(self.tabs.filter(\.awaitsConnect).count) \(pinging)\n"
                try? (Data(head.utf8) + (TabRestore.save(saved) ?? Data())).write(to: URL(fileURLWithPath: path))
            }
        }
        #endif
        installKeyMonitor()
        startSerialWatch()
    }

    /// Pulls every setting and every store back in after BackupManager has
    /// written a restored configuration over the live files. The window
    /// stays put and open sessions keep running — only the configuration
    /// changes underneath them.
    /// `files`: the configuration files that changed (nil = all of them, a
    /// restore). Sync passes only what it wrote, so a settings-only change
    /// does not re-read every store — and re-raise a corrupt-file alert for
    /// a file it never touched.
    func reloadAfterRestore(files: Set<String>? = nil) {
        // Posted FIRST, before the stores reload. Fold state (collapsedGroups
        // / collapsedHostSections) lives in `SidebarView`'s @State, seeded
        // once from UserDefaults at init — so a restore that wrote those keys
        // changed nothing on screen, and worse: `store.reloadFromDisk()` below
        // bumps `revision`, the sidebar's prune then intersects its PRE-restore
        // set with the restored groups, and the one-writer persist wrote that
        // back over what the restore had just put in the file. The view
        // re-seeds itself from the defaults on this notification.
        NotificationCenter.default.post(name: .sheepTermConfigurationRestored, object: nil)
        let defaults = UserDefaults.standard
        sessionLogging = defaults.object(forKey: "logSessions") as? Bool ?? true
        autoReconnect = defaults.object(forKey: "autoReconnect") as? Bool ?? true
        safePasteEnabled = defaults.object(forKey: "safePasteEnabled") as? Bool ?? true
        confirmDangerousCommands = defaults.object(forKey: "confirmDangerousCommands") as? Bool ?? true
        terminalTheme = defaults.string(forKey: "terminalTheme") ?? TerminalPalette.automaticID
        appAppearance = AppAppearance.stored(defaults.string(forKey: AppAppearance.key))
        terminalFontFamily = Theme.terminalFontFamily
        terminalFontSize = Double(Theme.terminalFontSize)
        terminalFontWeight = Theme.terminalFontWeight
        terminalFontSmoothing = Theme.terminalFontSmoothing
        showStatusBar = defaults.object(forKey: "showStatusBar") as? Bool ?? true
        statusShowSession = defaults.object(forKey: "statusShowSession") as? Bool ?? OptimizationPlan.Settings().statusShowSession
        statusShowHints = defaults.object(forKey: "statusShowHints") as? Bool ?? OptimizationPlan.Settings().statusShowHints
        statusShowIP = defaults.object(forKey: "statusShowIP") as? Bool ?? OptimizationPlan.Settings().statusShowIP
        statusShowClock = defaults.object(forKey: "statusShowClock") as? Bool ?? true
        statusShowFileServer = defaults.object(forKey: "statusShowFileServer") as? Bool ?? true
        statusShowTransfers = defaults.object(forKey: "statusShowTransfers") as? Bool ?? true
        statusConnectionStyle = ConnectionIndicator.stored(defaults.string(forKey: ConnectionIndicator.storageKey),
                                                           legacySheepShown: defaults.object(forKey: "statusShowSheep") as? Bool)
        sidebarWidth = SidebarWidth.own(stored: defaults.double(forKey: "sidebarWidth"))
        if files == nil || files!.contains("hosts.json") { store.reloadFromDisk() }
        if files == nil || files!.contains("credentials.json") { credentialStore.reloadFromDisk() }
        if files == nil || files!.contains("snippets.json") { snippetStore.reloadFromDisk() }
    }

    /// Team Share (LAN sharing + vault + team passphrase) was removed after
    /// the round-3 review; purge its leftovers so old installs don't carry
    /// them forever: the vault path/skip defaults, the plaintext-passphrase
    /// and KDF-salt defaults orphaned by earlier builds, and the Keychain
    /// team-passphrase item. Host passwords (same Keychain service, UUID
    /// accounts) are NOT touched.
    private func purgeTeamShareLeftovers() {
        for key in ["teamVaultPath", "teamVaultSkippedFiles", "teamPassphrase", "teamKeySalt"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        guard !PasswordVault.usesMemoryKeychain else { return }
        SecItemDelete([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Bestchaan.SheepTerm",
            kSecAttrAccount as String: "team-passphrase",
        ] as CFDictionary)
    }

    /// View → Add Hosts…, the sidebar button, and a group's context menu all
    /// land here. Presented by ContentView, for the same reason Reorder
    /// Groups is: the sidebar leaves the hierarchy when it is hidden.
    /// The switches as they stand, read the way Settings ▸ Optimization reads
    /// them (`OptimizationSettingsView.current`).
    func storedOptimization(_ d: UserDefaults = .standard) -> OptimizationPlan.Settings {
        typealias P = OptimizationPlan
        func bool(_ key: String, _ fallback: Bool) -> Bool { d.object(forKey: key) as? Bool ?? fallback }
        var s = P.Settings()
        s.sidebarAtLaunch = bool(SidebarLaunch.key, false)
        s.sidebarStaysOpen = bool(SidebarKeepOpen.key, false)
        s.groupColors = bool(GroupTree.groupColorsKey, GroupTree.groupColorsDefault)
        s.colouredBadges = (d.string(forKey: HostBadgeStyle.key).flatMap(HostBadgeStyle.init(rawValue:)) ?? .coloured) == .coloured
        s.showRecents = bool("showRecents", true)
        s.recentsShown = d.object(forKey: "recentsShown") as? Int ?? 5
        s.showStatusBar = showStatusBar
        s.connectionStatus = statusConnectionStyle.rawValue
        s.statusShowSession = statusShowSession
        s.statusShowHints = statusShowHints
        s.statusShowIP = statusShowIP
        s.statusShowClock = statusShowClock
        s.statusShowFileServer = statusShowFileServer
        s.statusShowTransfers = statusShowTransfers
        s.newTabButton = d.string(forKey: P.newTabButtonKey).flatMap(P.NewTabButton.init(rawValue:)) ?? .afterLastTab
        s.showHomeButton = bool(P.showHomeButtonKey, true)
        s.showSearchButton = bool(P.showSearchButtonKey, true)
        s.homePlace = d.string(forKey: P.homePlaceKey).flatMap(P.HomePlace.init(rawValue:)) ?? .tabStrip
        s.launchTab = P.launchTab(d)
        s.autoReconnect = autoReconnect
        s.autoPage = autoPage
        s.dangerGuard = confirmDangerousCommands
        s.safePaste = safePasteEnabled
        s.logSessions = sessionLogging
        s.aiEnabled = AIFeature.isEnabled(d)
        s.aiPanelShown = AIFeature.panelShown(stored: d.bool(forKey: AIPanelModel.shownKey), enabled: s.aiEnabled)
        s.features = Dictionary(uniqueKeysWithValues: P.Feature.allCases.map { ($0, P.Feature.isOn($0, in: d)) })
        return s
    }

    /// 6.1 (2), the user: whoever updates keeps what they had set. Once per
    /// Mac: a setup that is none of the presets becomes "My Settings", first
    /// in Optimize for and the one shown — so trying a preset never loses it.
    /// READ at launch, before anything can change a switch (Fable round 14),
    /// and kept on disk until decided (round 15); decided by
    /// `keepSetupBeforeUpdate(_:)` once Sync's first pull is in.
    typealias SetupBeforeUpdate = OptimizationPlan.SetupBeforeUpdate

    /// The setup as it stood at this build's first launch; nil once decided.
    func setupBeforeUpdate(_ d: UserDefaults = .standard) -> SetupBeforeUpdate? {
        OptimizationPlan.setupBeforeUpdate(d) { storedOptimization(d) }
    }

    /// Decides on `setup` (read at launch) against the presets as they are
    /// NOW — another Mac's "My Settings" pulled meanwhile is seen and not
    /// saved twice. The kept preset is made the one shown only while the
    /// switches still are that setup (a preset picked meanwhile stays).
    func keepSetupBeforeUpdate(_ setup: SetupBeforeUpdate, _ d: UserDefaults = .standard) {
        guard d.object(forKey: OptimizationPlan.beforeUpdateKey) == nil else { return }
        OptimizationPlan.markDecided(d)
        let saved = OptimizationPlan.loadSaved(d.data(forKey: OptimizationPlan.savedPresetsKey))
        // An edited Minimal/Standard (6.0 (52)) is that preset, not a setup of its own (Fable round 13).
        let edited = OptimizationPlan.loadBuiltIns(d.data(forKey: OptimizationPlan.builtInsKey))
        // A launch tab pinned when READ is not the user's: matched as what
        // ships, kept as it was (Fable rounds 19, 20).
        guard let list = OptimizationPlan.keepingBeforeUpdate(setup.settings, matchingAs: setup.forMatching, touched: setup.touched, saved: saved,
                                                              name: String(localized: "My Settings"), edited: edited) else { return }
        d.set(OptimizationPlan.encodeSaved(list), forKey: OptimizationPlan.savedPresetsKey)
        if OptimizationPlan.showsKept(setup.settings, now: storedOptimization(d)) {
            d.set("saved:" + list[0].id.uuidString, forKey: "optimizationBase")
        }
    }

    func showAddHosts(groupID: UUID? = nil, importFile: Bool = false) {
        addHostsRequest = AddHostsRequest(groupID: groupID, importFile: importFile)
    }

    /// Hosts ▸ Export Hosts… (6.0 (57)): every saved host as JSON, CSV or (SSH
    /// only) an OpenSSH config — names, addresses, ports, users, groups, jump
    /// hosts; never a password or a key (`HostListCodec`).
    func exportHostsViaPanel() {
        let entries = HostListCodec.entries(groups: store.groups) { [credentialStore] host in
            if !host.username.isEmpty { return host.username }
            return host.credentialID.flatMap { id in credentialStore.credentials.first { $0.id == id }?.username } ?? ""
        }
        guard !entries.isEmpty else { NSSound.beep(); return }
        let panel = NSSavePanel()
        let formats = HostListCodec.Format.allCases
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.addItems(withTitles: formats.map(\.label))
        let label = NSTextField(labelWithString: String(localized: "Format:"))
        let row = NSStackView(views: [label, popup])
        row.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        panel.accessoryView = row
        panel.nameFieldStringValue = formats[0].fileName
        let picker = FormatPicker(panel: panel, formats: formats)
        popup.target = picker
        popup.action = #selector(FormatPicker.changed(_:))
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let format = formats[max(0, popup.indexOfSelectedItem)]
        do {
            try HostListCodec.export(entries, as: format).write(to: url, atomically: true, encoding: .utf8)
            // A CSV has no jump column: said, not lost silently (Fable round 10).
            let jumps = entries.filter { $0.jump != nil }.count
            if format == .csv, jumps > 0 {
                let alert = SheepAlert()
                alert.messageText = String(localized: "Jump hosts not in the CSV: \(jumps)")
                alert.informativeText = String(localized: "JSON and OpenSSH config keep them.")
                alert.sheepStyled().runModal()
            }
            let others = HostListCodec.notInSSHConfig(entries)
            if format == .sshConfig, others > 0 {
                let alert = SheepAlert()
                alert.messageText = String(localized: "Hosts not in the OpenSSH config: \(others)")
                alert.informativeText = String(localized: "JSON and CSV keep them.")
                alert.sheepStyled().runModal()
            }
        } catch {
            let alert = SheepAlert()
            alert.alertStyle = .warning
            alert.messageText = String(localized: "Could not export \(url.lastPathComponent)")
            alert.informativeText = error.localizedDescription
            alert.sheepStyled().runModal()
        }
        withExtendedLifetime(picker) {}
    }

    /// Keeps the save panel's file name in step with the format picked.
    private final class FormatPicker: NSObject {
        let panel: NSSavePanel
        let formats: [HostListCodec.Format]
        init(panel: NSSavePanel, formats: [HostListCodec.Format]) { self.panel = panel; self.formats = formats }
        @objc func changed(_ sender: NSPopUpButton) {
            panel.nameFieldStringValue = formats[max(0, sender.indexOfSelectedItem)].fileName
        }
    }

    func showShareLink(groupID: UUID) {
        shareLinkRequest = ShareLinkRequest(groupID: groupID)
    }

    /// File → Import from Link… (nil), or an opened sheepterm:// link (prefilled).
    func showImportLink(_ link: String? = nil) {
        importLinkRequest = ImportLinkRequest(link: link)
    }

    func showGroupCredential(groupID: UUID) {
        groupCredentialRequest = GroupCredentialRequest(groupID: groupID)
    }

    /// Applies one credential to every SSH host in a group, and forgets the
    /// password cached for each identity it changed. The cache is keyed
    /// `user@address:port` and lives until quit, so without this the old
    /// username keeps authenticating with the old password for the rest of
    /// the session — the same trap `updateHost`'s caller (`HostEditSheet`)
    /// has to avoid one host at a time.
    func setGroupCredential(groupID: UUID, credential: Credential?) {
        let changed = store.setCredential(id: credential?.id,
                                          username: credential?.username,
                                          forGroupID: groupID)
        for change in changed { forgetCachedPassword(for: change.old) }
    }

    func exportGroup(_ group: HostGroup) {
        export([group], named: group.name)
    }

    private func export(_ groups: [HostGroup], named name: String) {
        let panel = NSSavePanel()
        if let type = UTType(filenameExtension: "sheepterm") {
            panel.allowedContentTypes = [type]
        }
        panel.nameFieldStringValue = "\(name).sheepterm"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            // Each group with its SUBTREE, flattened into one group whose
            // hosts carry their path below it (`GroupTree.exportable`) — a
            // group whose ancestor is exported too travels inside that one.
            let picked = Set(groups.map(\.id))
            let flattened = groups.filter { group in
                !GroupTree.ancestors(of: group.id, in: store.groups).contains { picked.contains($0.id) }
            }.compactMap { GroupTree.exportable($0.id, in: store.groups) }
            let data = try ShareCodec.encode(flattened, sender: ShareCodec.deviceName)
            try data.write(to: url, options: .atomic)
        } catch {
            // `try?` here meant a full disk or a read-only folder produced no
            // file and no word — the panel closed as if it had worked.
            let alert = SheepAlert()
            alert.alertStyle = .warning
            alert.messageText = String(localized: "The group could not be exported")
            alert.informativeText = "\(url.lastPathComponent): \(error.localizedDescription)"
            alert.addButton(withTitle: String(localized: "OK"))
            alert.sheepStyled().runModal()
        }
    }

    /// Opening a .sheepterm file (Finder double-click, `open`, drag onto the
    /// Dock icon). Routed through the app delegate rather than SwiftUI's
    /// `.onOpenURL`, because WindowGroup answers an opened document by
    /// spawning a SECOND window — and two windows share AppModel.shared and
    /// the very same TerminalView instances, so the terminal blanks and
    /// reparents between them.
    func importFile(at url: URL) {
        // Case-insensitively: the Import menu goes through UTType, which does
        // not care, and a file called `.SHEEPTERM` used to open silently.
        guard url.pathExtension.lowercased() == "sheepterm" else { return }
        guard let payload = decodeImport(at: url) else { return }
        // Never import silently — same confirmation as the menu path.
        confirmImport(payload)
    }

    func importGroupViaPanel() {
        let panel = NSOpenPanel()
        if let type = UTType(filenameExtension: "sheepterm") {
            panel.allowedContentTypes = [type, .json]
        }
        guard panel.runModal() == .OK, let url = panel.url,
              let payload = decodeImport(at: url) else { return }
        confirmImport(payload)
    }

    /// A file that cannot be read or decoded used to do NOTHING — no dialog,
    /// no log — which for a double-clicked .sheepterm looks like the app
    /// ignored the click. Say what went wrong instead.
    private func decodeImport(at url: URL) -> SharePayload? {
        do {
            return try ShareCodec.decode(try Data(contentsOf: url))
        } catch {
            let alert = SheepAlert()
            alert.alertStyle = .warning
            alert.messageText = String(localized: "Could not import \(url.lastPathComponent)")
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: String(localized: "OK"))
            alert.sheepStyled().runModal()
            return nil
        }
    }

    /// Forgets the session-cached password for one connection. The cache is
    /// keyed user@address:port and lived until quit, so a credential the
    /// user DELETED, or a host whose identity was edited, kept authenticating
    /// with the old password for the rest of the session.
    func forgetCachedPassword(for host: Host) {
        for key in passwordCache.keys where SessionPasswordKey.isLogin(key, user: host.username, address: host.address, port: host.port) {
            passwordCache.removeValue(forKey: key)
        }
    }

    func forgetCachedPasswords(forCredential id: UUID) {
        for host in store.groups.flatMap(\.hosts) where host.credentialID == id {
            forgetCachedPassword(for: host)
        }
    }

    /// Quit: every SSH/serial worker stopped and every log closed and
    /// flushed before the process exits. Synchronous by design — there is
    /// no "later" after applicationShouldTerminate returns.
    ///
    /// Two phases, and the split is the whole reason this is not a one-liner.
    /// Phase 1 starts every tab's shutdown without waiting for any of it, so
    /// the fifteenth tab's log close is queued microseconds after the first
    /// one's. Phase 2 then waits for all of them against ONE pair of absolute
    /// deadlines. The old shape did both per tab, in a loop, so a bound that
    /// was honest for one tab was paid once per tab by the user who had more.
    /// Measured against ten tabs on a volume that never completes a write:
    /// 35.0 s unbounded, 17.1 s bounded per tab (2 s × tabs in the worst
    /// case), 2.0 s this way. Ten healthy tabs: 0.002 s.
    func shutdownSessionsForQuit() {
        // Before anything closes: the tabs as they are now, for the next launch.
        saveOpenTabs()
        // Phase 1 — nothing here waits. See `beginShutdownForQuit`.
        var flushes: [QuitLogFlush] = []
        // Servers stop (each sweeps its upload temps) and Files tabs close
        // (a cancelled download removes its part file).
        FileServerModel.shared.stopAll()
        // Those stops finish on their own queues; at quit nothing will, so
        // the hidden temps they would have removed are swept here (review
        // 5.0 (58)): the backups folder and every Files tab's folder.
        FileServerPlan.sweepTemps(in: FileServerModel.shared.writeFolder)
        var sweep: [URL] = []
        for tab in tabs {
            switch tab.content {
            case .ssh(let controller): flushes.append(controller.beginShutdownForQuit())
            case .serial(let controller): flushes.append(controller.beginShutdownForQuit())
            case .files(let controller):
                controller.close()
                sweep.append(controller.localPath)
            case .ping(let controller): controller.close()
            case .desktop(let controller): controller.close()
            case .local, .web: break    // no worker, no log
            }
        }
        // After EVERY tab has closed: a sweep between two closes could take
        // the part file of a tab sharing the folder mid-rename (review 6.0).
        for folder in sweep { FileServerPlan.sweepTemps(in: folder) }
        guard !flushes.isEmpty else { return }

        // Phase 2 — one budget for the whole quit, taken once, in
        // `QuitLogFlush.waitForAll` (there rather than here so that
        // Tests/backpressure can run the real thing against real loggers).
        let unflushed = QuitLogFlush.waitForAll(flushes)
        guard !unflushed.isEmpty else { return }
        reportUnflushedLogs(unflushed)
    }

    /// A log whose tail could not be written is evidence that is quietly
    /// missing — the one failure in this whole path the user cannot see for
    /// themselves, and would otherwise meet weeks later as a file that stops
    /// mid-sentence. Said once, at the end of the quit, naming the sessions:
    /// an NSAlert because it is the last moment anything of ours is on
    /// screen, and the same idiom `askAboutLiveSessions` already uses for the
    /// other question ⌘Q has to ask. It only ever appears when a volume
    /// stopped accepting writes.
    private func reportUnflushedLogs(_ unflushed: [QuitLogFlush]) {
        let names = unflushed.map(\.session)
        // Per log, which of the three things happened, because they point at
        // different parts of the file: the volume refused a write at some
        // point (the hole is wherever that was — an hour ago, with the tail
        // landed fine; the session was told at the time), the shutdown threw
        // away output the session had already received (an amount, at the
        // end), or the last writes never landed (too slow). The first used
        // to be reported with the third's words, sending the user to the
        // wrong end of the file.
        func detail(_ flush: QuitLogFlush) -> String {
            if flush.writesWereRefused {
                return String(localized: "a write was refused earlier in the session, so the file has a hole")
            }
            if flush.droppedBytes > 0 {
                // "up to": the count is an upper bound by at most one chunk
                // (the one between being refused and being released is in
                // both terms of the reading), and the alert must not present
                // a bound as a measurement.
                return String(localized: "up to \(ByteCountFormatter.string(fromByteCount: Int64(flush.droppedBytes), countStyle: .file)) of output at the end not written")
            }
            return String(localized: "the last writes did not land in time")
        }
        // The post-mortem copy: an alert is dismissed and gone, and this is
        // the half that is still there tomorrow.
        NSLog("SheepTerm: quit could not complete %d session log(s) — %@",
              names.count,
              unflushed.map { "\($0.session) (\(detail($0)))" }.joined(separator: ", "))
        let alert = SheepAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "The end of \(names.count) session logs could not be written.")
        let listed = unflushed.prefix(8).map { flush in
            var line = "• \(flush.session)"
            if let name = flush.logName { line += " — \(name)" }
            return line + " (\(detail(flush)))"
        }.joined(separator: "\n")
        let more = unflushed.count > 8 ? "\n• " + String(localized: "and \(unflushed.count - 8) more") : ""
        let lead = names.count == 1
            ? String(localized: "This log does not match its session.")
            : String(localized: "These logs do not match their sessions.")
        let waited = String(localized: "SheepTerm waited up to \(Int(QuitLogFlush.budget)) seconds for the disk before quitting. What each one is missing:")
        alert.informativeText = "\(lead) \(waited)\n\n\(listed)\(more)"
        alert.addButton(withTitle: String(localized: "OK"))
        // …but not when the Mac is logging out, restarting or shutting down.
        // This alert asks nothing — it reports. A modal that reports during a
        // restart does not inform anybody: nobody is looking at the screen,
        // macOS shows "SheepTerm cancelled the restart", and the restart the
        // user asked for does not happen until they come back and dismiss a
        // dialog about a log file. The NSLog above is the copy that survives
        // and is the one they would read afterwards anyway. A quit the user
        // typed still gets the alert, because then they ARE looking.
        guard !Self.quitIsFromLogoutOrRestart() else { return }
        alert.sheepStyled().runModal()
    }

    /// Why this quit happened, as far as the Apple Event says. `nil` for ⌘Q
    /// and for the red button — those carry no reason, which is exactly the
    /// case where someone is at the keyboard.
    ///
    /// The MECHANISM this rests on, so nobody removes it by accident: the
    /// answer is only there while the quit Apple Event is being dispatched.
    /// `applicationShouldTerminate` calls `shutdownSessionsForQuit` and this
    /// synchronously, on the main thread, inside that dispatch — a nested
    /// `runModal` is still on the same stack. If the quit ever becomes
    /// `.terminateLater` with the flush continued asynchronously,
    /// `currentAppleEvent` is nil by the time this runs, the guard passes,
    /// and the alert is back to cancelling restarts with no test to say so.
    /// Keep the quit path synchronous, or carry the reason across yourself.
    private static func quitIsFromLogoutOrRestart() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              let reason = event.attributeDescriptor(forKeyword: kAEQuitReason)?.enumCodeValue
        else { return false }
        switch Int(reason) {
        case Int(kAELogOut), Int(kAEReallyLogOut), Int(kAEShowRestartDialog),
             Int(kAERestart), Int(kAEShowShutdownDialog), Int(kAEShutDown):
            return true
        default:
            return false
        }
    }

    /// Shared guard for every .sheepterm import path (menu panel, Finder
    /// double-click): nothing is imported without an explicit accept, and
    /// duplicates are resolved by the user — never silently (spec 0.4).
    /// A file normally holds ONE group — nothing in this app writes a
    /// multi-group file any more (a group's subtree travels inside it as
    /// paths, `GroupTree.exportable`, so exporting a group brings its
    /// subgroups with it). One that arrives from elsewhere is still read: each
    /// group gets its own dialog, in file order, and Cancel on one skips THAT
    /// group only rather than throwing away the rest.
    ///
    /// Hygiene runs over every group first, so the count the user is shown is
    /// the whole file's, and the corrections are named once.
    func confirmImport(_ payload: SharePayload) {
        var groups = payload.allGroups
        let hygiene = ConfigurationHygiene.sanitize(&groups, emptyGroupName: String(localized: "Imported Group"), paths: true)
        // Deduped HERE, before any count is shown: `applyImport` collapses a
        // row the file repeated exactly, so "Import “Lab” (12 hosts)?" over
        // such a file was a promise of twelve that only eleven kept. The SAME
        // function the store uses (`HostStore.importRows`), and after hygiene,
        // for the reason `dedupedExactRepeats` documents — two rows only
        // BECOME identical once a stripped control character has been applied.
        // Counted PER GROUP: the note belongs on the dialog of the group whose
        // rows were collapsed. On the first dialog it read as a fact about
        // that group, which for a twelve-group file it usually was not.
        var repeated = [Int](repeating: 0, count: groups.count)
        for index in groups.indices {
            let before = groups[index].hosts.count
            groups[index].hosts = HostStore.importRows(groups[index].hosts)
            repeated[index] = before - groups[index].hosts.count
        }
        // Said once: the same hygiene paragraph under twelve dialogs is noise.
        var hygieneNote = hygiene.summary.map { "\n\n\($0)" } ?? ""
        for (index, group) in groups.enumerated() {
            var corrections = hygieneNote
            hygieneNote = ""
            // Short: one line per fact, read at a glance.
            if repeated[index] > 0 {
                corrections += "\n\n" + String(localized: "\(repeated[index]) repeated rows collapsed.")
            }
            confirmImport(group: group, sender: payload.sender, corrections: corrections)
        }
    }

    private func confirmImport(group: HostGroup, sender rawSender: String, corrections: String) {
        let sender = Self.sanitizedForDialog(rawSender)
        // Control characters in a stored group or host name would break the
        // sidebar — strip them from the value itself, not just the dialog.
        // Host names reach further than the group name does: the sidebar, the
        // tab title, and SessionLogger's file name — which only replaces "/"
        // and ":". `ConfigurationHygiene` also narrows a port that is not a
        // port; it is the SAME pass `BackupManager` runs on a restore, so the
        // two ways someone else's file becomes your configuration cannot
        // drift apart again.
        // Hygiene already ran over the whole payload in the caller; the
        // corrections it found are named in the FIRST dialog. (Not silent: a
        // name that was trimmed or a baud that was replaced is still the
        // user's data, and they get to see what changed before accepting.)
        guard let existing = store.existingGroup(matching: group) else {
            let alert = SheepAlert()
            // Counts on the message line, detail short. `corrections` is the
            // exception — it names changes made to the user's own data and is
            // allowed to run long (SheepAlert stays centred either way).
            // A group can be all subgroups and no hosts (someone exported a
            // group they had only set up): "0 hosts" alone reads like an empty
            // file, so the subgroups are named instead of left unsaid.
            let subgroups = group.displayedSections.count
            alert.messageText = group.hosts.isEmpty && subgroups > 0
                ? String(localized: "Import “\(group.name)” (\(subgroups) subgroups)?")
                : String(localized: "Import “\(group.name)” (\(group.hosts.count) hosts)?")
            alert.informativeText = String(localized: "From \(sender). Passwords are not included.") + corrections
            alert.addButton(withTitle: String(localized: "Import"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            if alert.sheepStyled().runModal() == .alertFirstButtonReturn {
                importAsNewGroup(group)
            }
            return
        }

        // 0.4 (ก): duplicate group — three choices, both host counts shown.
        let alert = SheepAlert()
        // Through `sanitizedForDialog` like the incoming side: a stored name
        // can still hold what the dialog should not print raw.
        alert.messageText = String(localized: "“\(Self.sanitizedForDialog(existing.name))” already exists")
        // The three buttons say what the choices do; this line only has to
        // say what is on each side of it.
        // Same shape as the new-group dialog above: a subgroups-only file said
        // "The file from Mac: 0.", which reads as an empty file rather than as
        // the subgroups it is bringing. Ours counts the whole subtree — what
        // the merge pairs against.
        let incomingSubgroups = group.displayedSections.count
        let theirs = group.hosts.isEmpty && incomingSubgroups > 0
            ? String(localized: "\(incomingSubgroups) subgroups")
            : "\(group.hosts.count)"
        let ours = HostStore.hostCount(ofGroupIDs: [existing.id], in: store.groups)
        alert.informativeText = String(localized: "Yours: \(ours) hosts. The file from \(sender): \(theirs).")
            + corrections
        alert.addButton(withTitle: String(localized: "Merge into Existing"))
        alert.addButton(withTitle: String(localized: "Create New Group"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        switch alert.sheepStyled().runModal() {
        case .alertFirstButtonReturn:
            resolveImportConflicts(group, into: existing)
        case .alertSecondButtonReturn:
            importAsNewGroup(group)
        default:
            break
        }
    }

    /// 0.4 (ข): ask Replace/Keep for each conflicting host, showing what
    /// differs, with an apply-to-all checkbox. Nothing is written until
    /// every conflict has an answer — Cancel aborts the whole import.
    private func resolveImportConflicts(_ incoming: HostGroup, into existing: HostGroup) {
        let conflicts = store.conflictingHosts(incoming: incoming, existing: existing)
        // Keyed by the ROW the pairing chose, not by the incoming host's id: a
        // file can carry two rows with one id (hand-written, or one host
        // copied and re-addressed), and then one answer decided both of them.
        var decisions: [Int: Bool] = [:]
        var applyToAll: Bool?
        for (index, pair) in conflicts.enumerated() {
            if let applyToAll {
                decisions[pair.incomingIndex] = applyToAll
                continue
            }
            let alert = SheepAlert()
            alert.messageText = String(localized: "Host “\(Self.sanitizedForDialog(pair.incoming.name))” exists in both")
            alert.informativeText = Self.importDiffDescription(incoming: pair.incoming, existing: pair.existing)
                + "\n\n" + String(localized: "Replace uses the file's version — your saved password reference is kept. Keep leaves your version untouched.")
            alert.addButton(withTitle: String(localized: "Replace"))
            alert.addButton(withTitle: String(localized: "Keep"))
            alert.addButton(withTitle: String(localized: "Cancel Import"))
            let remaining = conflicts.count - index - 1
            let checkbox = NSButton(
                checkboxWithTitle: String(localized: "Apply to the remaining \(remaining) conflicting host(s)"),
                target: nil, action: nil
            )
            alert.accessoryView = checkbox
            let response = alert.sheepStyled().runModal()
            if response == .alertThirdButtonReturn { return } // abort — nothing written yet
            let replace = response == .alertFirstButtonReturn
            decisions[pair.incomingIndex] = replace
            if checkbox.state == .on { applyToAll = replace }
        }
        _ = store.applyImport(incoming, action: .merge, replace: decisions)
    }

    /// 0.4 (ค)5: file-sourced text shown in a dialog is stripped of
    /// control characters and capped at 64 characters. This is the DIALOG
    /// half — the sender line and the diff rows, which are not stored
    /// anywhere. The rule itself lives in `ConfigurationHygiene`, so what is
    /// SHOWN and what is SAVED can never disagree about it.
    private static func sanitizedForDialog(_ text: String) -> String {
        ConfigurationHygiene.sanitizedName(text)
    }

    /// 0.4 (ข): shows exactly which fields differ between the two entries.
    private static func importDiffDescription(incoming: Host, existing: Host) -> String {
        var diffs: [String] = []
        // CLEANED names, as `HostStore.sameForImport` compares them: a conflict
        // raised by another field used to carry a "name: sw 1 → sw 1" line
        // too, for a stored name that still held a raw U+2028.
        if ConfigurationHygiene.cleanedName(incoming.name) != ConfigurationHygiene.cleanedName(existing.name) {
            diffs.append(String(localized: "name: \(sanitizedForDialog(existing.name)) → \(sanitizedForDialog(incoming.name))"))
        }
        if incoming.address != existing.address {
            diffs.append(String(localized: "address: \(sanitizedForDialog(existing.address)) → \(sanitizedForDialog(incoming.address))"))
        }
        if incoming.port != existing.port {
            diffs.append(String(localized: "port: \(String(existing.port)) → \(String(incoming.port))"))
        }
        if incoming.username != existing.username {
            diffs.append(String(localized: "username: \(sanitizedForDialog(existing.username)) → \(sanitizedForDialog(incoming.username))"))
        }
        // No cipher / agent-forwarding lines: a Replace keeps ours (the file
        // cannot set either since 4.1 (37)), so naming them would describe a
        // change that never happens.
        // `sameForImport` raises a conflict on the family, so the dialog has
        // to be able to name it — a family-only difference used to read
        // "The two entries differ." and nothing else.
        if incoming.highlightVendor != existing.highlightVendor {
            diffs.append(String(localized: "device family: \(existing.highlightVendor.localizedLabel) → \(incoming.highlightVendor.localizedLabel)"))
        }
        if (incoming.disablePaging ?? false) != (existing.disablePaging ?? false) {
            diffs.append(String(localized: "disable paging: \(onOff(existing.disablePaging ?? false)) → \(onOff(incoming.disablePaging ?? false))"))
        }
        if incoming.skipsLog != existing.skipsLog {
            diffs.append(String(localized: "don't log this session: \(onOff(existing.skipsLog)) → \(onOff(incoming.skipsLog))"))
        }
        // The saved-bastion id never travels (ShareCodec strips it, a Replace
        // keeps ours); a TYPED bastion does, and `sameForImport` compares it.
        if incoming.jumpSpecValue != existing.jumpSpecValue {
            diffs.append(String(localized: "jump host: \(existing.jumpSpecValue.map { Self.sanitizedForDialog($0) } ?? String(localized: "none")) → \(incoming.jumpSpecValue.map { Self.sanitizedForDialog($0) } ?? String(localized: "none"))"))
        }
        return diffs.isEmpty
            ? String(localized: "The two entries differ.")
            : String(localized: "Differences (yours → file):") + "\n" + diffs.joined(separator: "\n")
    }

    /// "on" / "off" in the change lists of the import and save dialogs.
    private static func onOff(_ on: Bool) -> String {
        on ? String(localized: "on") : String(localized: "off")
    }

    var selectedTab: SessionTab? {
        tabs.first { $0.id == selectedID }
    }

    /// Keyboard focus belongs to the terminal, like Terminal.app — sidebar
    /// clicks must not strand it on the List (a non-text view leaves the
    /// input-source switcher HUD with no caret to anchor to, so macOS shows
    /// the big centered panel instead of the small caret badge).
    func focusActiveTerminal() {
        guard let tab = selectedTab else { return }
        // A card that is up is what takes keys there: asked itself, the text half typed in it stays as it is.
        if paneContent(ofSession: tab.id)?.focusPrompt() == true { return }
        let view: NSView
        switch tab.content {
        case .local(let controller): view = controller.terminalView
        case .ssh(let controller): view = controller.terminalView
        case .serial(let controller): view = controller.terminalView
        case .web(let controller): view = controller.keyView
        case .files(let controller): view = controller.keyView
        case .ping(let controller): view = controller.keyView
        case .desktop(let controller): view = controller.keyView
        }
        view.window?.makeFirstResponder(view)
    }

    /// The selected tab's terminal view, whatever kind of session it is —
    /// all three sessions host the same `SheepVTRender.TerminalView`.
    var activeTerminalView: TerminalView? {
        guard let tab = selectedTab else { return nil }
        switch tab.content {
        case .local(let controller): return controller.terminalView
        case .ssh(let controller): return controller.terminalView
        case .serial(let controller): return controller.terminalView
        case .web, .files, .ping, .desktop: return nil
        }
    }

    /// What Find… and Clear Scrollback can act on in the tab in front: the
    /// same split as `activeTerminalView` / `selectedWebController` above.
    var searchTarget: ViewMenuLayout.SearchTarget {
        switch selectedTab?.content {
        case .local, .ssh, .serial: return .terminal
        case .web: return .web
        case .files, .ping, .desktop, nil: return .none
        }
    }

    /// Find in scrollback. SheepVT ships the search engine AND the find bar
    /// (`FindBar`, anchored top-trailing inside the terminal view) wired to
    /// the standard `performTextFinderAction:` responder action — the menu
    /// items just have to reach it. The action is sent STRAIGHT to the
    /// terminal view rather than down the responder chain from nil: with the
    /// sidebar search field or the find bar's own field focused, chain
    /// dispatch would land somewhere else entirely.
    private func sendFinderAction(_ action: NSTextFinder.Action) {
        // A web tab has its own find field in its bar (WKWebView.find).
        if let web = selectedWebController {
            switch action {
            case .nextMatch: web.findNext(backwards: false)
            case .previousMatch: web.findNext(backwards: true)
            default: web.showFind()
            }
            return
        }
        guard let view = activeTerminalView else { return }
        // The view reads the requested action off the sender's tag, so the
        // sender has to be a tagged NSMenuItem.
        let sender = NSMenuItem()
        sender.tag = action.rawValue
        NSApp.sendAction(#selector(NSResponder.performTextFinderAction(_:)), to: view, from: sender)
    }

    func showFind() { sendFinderAction(.showFindInterface) }
    func findNextMatch() { sendFinderAction(.nextMatch) }
    func findPreviousMatch() { sendFinderAction(.previousMatch) }
    func useSelectionForFind() { sendFinderAction(.setSearchString) }

    /// Discards the lines that scrolled off the top; the visible screen and
    /// the shell's own state are left alone (same meaning as Terminal.app's
    /// Clear Scrollback, not a reset).
    func clearScrollback() {
        activeTerminalView?.clearScrollback()
    }

    // MARK: - Web tabs

    /// The focused session's web controller, when it is a web tab.
    var selectedWebController: WebTabController? {
        if case .web(let controller)? = selectedTab?.content { return controller }
        return nil
    }

    /// ⌘L: the URL field on a web tab, Clear Scrollback anywhere else.
    func commandL() {
        if let web = selectedWebController { web.focusLocation() } else { clearScrollback() }
    }

    func reloadWebPage() { selectedWebController?.reload() }
    func webGoBack() { selectedWebController?.goBack() }
    func webGoForward() { selectedWebController?.goForward() }

    /// View → Clear Website Data…: every cookie, cache and storage the web
    /// tabs keep (`WKWebsiteDataStore.default()`), after a confirm.
    func clearWebsiteData() {
        let alert = SheepAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Clear website data?")
        alert.informativeText = String(localized: "Cookies, logins and caches of every web tab are removed. Open pages may sign you out.")
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.addButton(withTitle: String(localized: "Clear"))
        guard alert.sheepStyled().runModal() == .alertSecondButtonReturn else { return }
        let store = WKWebsiteDataStore.default()
        store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {}
        WebFavicon.clear()
    }

    /// File / ＋ → New Web Tab: an empty web tab, URL field focused — no form.
    func newWebTab() {
        open(host: .emptyWebTab())
    }

    /// Web tab chip / pane header → Save as Host…: Add Host on Web, prefilled
    /// with the page's title and URL. Nothing for an empty tab.
    func saveWebTabAsHost(_ tab: SessionTab) {
        guard case .web(let controller) = tab.content, let prefill = controller.saveAsHostPrefill else {
            NSSound.beep()
            return
        }
        quickConnect = QuickConnectRequest(kind: .web, addOnly: true, webPrefill: prefill)
    }

    /// Recent → Save as Host…: the Add Host form, filled from the recent
    /// (`RecentSave`); nothing is saved until its Add.
    func saveRecentAsHost(_ recent: Host) {
        switch RecentSave.plan(for: recent, saved: store.groups.flatMap(\.hosts),
                               credentialExists: { self.credentialStore.credential(for: $0) != nil }) {
        case .web(let name, let url):
            quickConnect = QuickConnectRequest(kind: .web, addOnly: true, webPrefill: (name, url))
        case .ssh(let host):
            quickConnect = QuickConnectRequest(kind: .ssh, addOnly: true, sshPrefill: host)
        case .telnet(let host):
            // The same field carries it: the form takes the prefill of its own kind.
            quickConnect = QuickConnectRequest(kind: host.kind, addOnly: true, sshPrefill: host)
        case .unsupported, .alreadySaved:
            NSSound.beep()
        }
    }

    /// Opens a Files tab for a saved/typed SSH host (SFTP, SCP fallback) or a
    /// typed `ftp://` / `tftp://` target. The login is resolved the way a
    /// terminal session resolves it: the credential's username, its Keychain
    /// password, else this run's session cache — else the tab asks.
    ///
    /// An SSH tab of the same saved host that is up lends its connection:
    /// the Files tab opens SFTP as a second channel there (no second login,
    /// through its jump host too) and connects on its own only when that
    /// fails. `session` is the tab to try first.
    func openFiles(_ target: Host, proto: RemoteEndpoint.Proto, session: SSHTerminalController? = nil) {
        var host = target.completed(from: store.groups.flatMap(\.hosts), when: .needsCompletion)
        let sharing = target.filesProto == nil && proto != .ftp && proto != .tftp
        let hostID = target.id
        let lender: () -> SSHChannelBridge? = { [weak self, weak session] in
            if let bridge = session?.openChannelBridge() { return bridge }
            guard let self else { return nil }
            for tab in self.tabs {
                if case .ssh(let other) = tab.content, other !== session, other.host.id == hostID,
                   let bridge = other.openChannelBridge() { return bridge }
            }
            return nil
        }
        // A host reached through a bastion: the Files tab does not tunnel
        // yet — say so rather than dial the device directly. (An open tab
        // of it lends its connection, which already goes through.)
        let canLend = sharing && (session?.canLendConnection == true || tabs.contains { tab in
            if case .ssh(let other) = tab.content { return other.host.id == hostID && other.canLendConnection }
            return false
        })
        // Through a jump of its own OR its group's (6.1 Via Jump Server):
        // `JumpTarget.resolve` is the one rule (Fable round 2: a group's jump
        // was missed and the device dialled directly).
        let throughJump: Bool = {
            if case .none = JumpTarget.resolve(host: host, saved: store.groups.flatMap(\.hosts), groups: store.groups) { return false }
            return true
        }()
        if throughJump && !canLend {
            let alert = SheepAlert()
            alert.messageText = String(localized: "Open File does not go through a jump host yet.")
            alert.informativeText = String(localized: "“\(host.name)” is reached through a jump host. Connect its SSH tab first — the Files tab then rides that connection.")
            alert.addButton(withTitle: String(localized: "OK"))
            alert.sheepStyled().runModal()
            return
        }
        let credential = host.credentialID.flatMap { credentialStore.credential(for: $0) }
        if let credential, !credential.username.isEmpty { host.username = credential.username }
        let password = (session?.refusedPasswords ?? .init()).first(
            of: credential.flatMap { credentialStore.password(for: $0) }, cachedPassword(for: host), user: host.username)
        let endpoint = RemoteEndpoint(proto: proto, host: host.address, port: host.port,
                                      username: host.username, password: password,
                                      legacyAlgorithms: (host.cipherMode ?? .auto) != .modern)
        let title = target.filesProto == nil ? host.name : "\(host.username.isEmpty ? "" : host.username + "@")\(host.address)"
        let controller = FilesTabController(endpoint: endpoint, title: title)
        if sharing { controller.sharedSession = lender }
        controller.reachedThroughJump = throughJump
        // The SSH tab it was opened from asks for it next time, too.
        controller.onRefused = { [weak session] user, password in session?.refusedPasswords.note(user: user, password: password) }
        let tab = SessionTab(content: .files(controller), title: title)
        controller.onStatus = { [weak tab] status in tab?.statusInfo = status }
        controller.onCloseTab = { [weak self, weak tab] in
            guard let self, let tab else { return }
            self.close(tab: tab)
        }
        // A click in the pane makes it the selected session (a split: ⌘W
        // and the status bar must act on the pane that was clicked).
        controller.onFocus = { [weak self, weak tab] in
            guard let self, let tab, self.selectedID != tab.id else { return }
            self.selectedID = tab.id
        }
        if attach(tab) { selectedID = tab.id }
        controller.start()
    }

    /// The Ping tab (6.0 (2)). `targets` (a sidebar host / SSH tab ▸ Ping,
    /// `ping …` in the connect box) go to the focused Ping tab, else the
    /// last one, else a new one; ＋ / File ▸ New Ping… always opens a new,
    /// empty tab. Nothing pings until a target is added.
    func openPing(_ targets: [String] = [], inNewTab: Bool = false, started: Bool = true) {
        if !inNewTab, !targets.isEmpty {
            let pings = tabs.compactMap { tab -> (SessionTab, PingTabController)? in
                if case .ping(let controller) = tab.content { return (tab, controller) }
                return nil
            }
            if let (tab, controller) = pings.first(where: { $0.0.id == selectedID }) ?? pings.last {
                controller.add(targets: targets)
                selectedID = tab.id
                return
            }
        }
        let controller = PingTabController()
        let tab = SessionTab(content: .ping(controller), title: PingTabController.title(count: 0))
        // It keeps half its tab at least (PaneLayout.keepsWhole).
        book.compactSessions.insert(tab.id)
        // Read the hosts when a row is added, not when the tab opened: a host
        // saved or renamed later still names its row (review 6.0 (2)).
        controller.savedName = { [weak self] address in
            guard let self else { return nil }
            return PingPlan.savedName(for: address, in: self.store.groups.flatMap(\.hosts))
        }
        controller.onTitleChange = { [weak tab] title in tab?.title = title }
        controller.onStatus = { [weak tab] status in tab?.statusInfo = status.isEmpty ? nil : status }
        controller.onFocus = { [weak self, weak tab] in
            guard let self, let tab, self.selectedID != tab.id else { return }
            self.selectedID = tab.id
        }
        controller.onOpenSSH = { [weak self] address in
            guard let self else { return }
            // The saved host on that address, else a typed target.
            if let host = self.store.groups.flatMap(\.hosts).first(where: { $0.kind == .ssh && $0.address.lowercased() == address.lowercased() }) {
                self.open(host: host)
            } else if let host = ConnectParser.parse(address, requireHostShape: false) {
                self.open(host: host)
            }
        }
        if attach(tab) { selectedID = tab.id }
        controller.start()
        controller.add(targets: targets, started: started)
    }


    // MARK: Reopen Last Tabs (6.1 (35), `TabRestore`)

    /// What a pane is, for `open-tabs.json`; nil = not kept (a Files tab, an
    /// empty Ping tab).
    private func restorePane(_ id: UUID) -> TabRestore.Pane? {
        guard let tab = tabs.first(where: { $0.id == id }) else { return nil }
        // A family the FINGERPRINT chose is not a saved choice (as in `reconnect`).
        func scrubbed(_ host: Host) -> Host {
            var host = host
            if !tab.vendorManuallyChosen && tab.highlightVendor != .auto { host.vendor = .auto }
            return host
        }
        switch tab.content {
        // A log opened read-only is not a shell: it came back as one (6.2 (15)).
        case .local(let controller): return controller.logFile == nil ? .local : nil
        case .ssh(let controller): return .host(scrubbed(controller.hostToKeep))
        case .serial(let controller): return controller.isShared ? nil : .host(scrubbed(controller.host))
        case .web(let controller): return .host(controller.host)
        case .ping(let controller):
            let targets = controller.rows.map(\.address)
            return targets.isEmpty ? nil : .ping(targets)
        // The host as saved: no typed password, nothing dialled until Connect.
        case .desktop(let controller): return .host(controller.hostToKeep)
        case .files: return nil
        }
    }

    /// Written at quit while the setting is on; taken away while it is off
    /// (turning it on never brings back a window from weeks ago).
    private func saveOpenTabs() {
        let url = HostStore.openTabsURL
        let on = UserDefaults.standard.bool(forKey: TabRestore.settingKey)
        let saved = on ? TabRestore.snapshot(book.workspaces, selected: selectedID, pane: restorePane) : TabRestore.Saved(tabs: [], selected: nil)
        switch TabRestore.quitWrite(settingOn: on, restorePending: launchRestorePending, tabsToSave: saved.tabs.count) {
        case .keep: return
        case .remove: try? FileManager.default.removeItem(at: url)
        case .write:
            guard let data = TabRestore.save(saved) else { try? FileManager.default.removeItem(at: url); return }
            try? data.write(to: url, options: .atomic)
        }
    }

    /// The launch's restore is queued and has not run (6.1 (52)): a quit in
    /// that turn must not write an empty list over last time's tabs.
    private var launchRestorePending = false

    /// Last time's tabs, in their order and layout. Nothing is dialled: SSH,
    /// Telnet and console panes wait on their card's Connect, Ping rows come
    /// back stopped. A console whose cable is gone is left out. False =
    /// nothing was brought back.
    private func restoreTabs() -> Bool {
        guard UserDefaults.standard.bool(forKey: TabRestore.settingKey),
              let saved = TabRestore.load(try? Data(contentsOf: HostStore.openTabsURL)) else { return false }
        // A tab opened before the restore ran (a link or a file at launch) keeps the focus.
        let alreadyOpen = tabs.isEmpty ? nil : selectedID
        var front: [Int: UUID] = [:]
        for (index, node) in saved.tabs.enumerated() {
            if let first = openPanes(node, deferred: true) { front[index] = first }
        }
        guard !front.isEmpty else { return false }
        if let chosen = TabRestore.launchFocus(selected: saved.selected, front: front, alreadyOpen: alreadyOpen) {
            selectedID = chosen
        }
        return true
    }

    /// One tab of `node`'s panes, laid out as it says; the first pane's
    /// session, nil when none opened. `deferred` (a launch): nothing is
    /// dialled; else (a saved split the user opened) every pane connects —
    /// the first `PaneLayout.maxPanes` of them (`TabRestore.openable`, before
    /// anything opens): a split of 200 panes never starts 200 connections.
    @discardableResult
    private func openPanes(_ node: TabRestore.Node, deferred: Bool) -> UUID? {
        guard let node = TabRestore.openable(node) else { return nil }
        var opened: [UUID] = []
        for pane in node.panes {
            let before = Set(tabs.map(\.id))
            switch pane {
            case .local:
                newLocalTab()
            case .ping(let targets):
                openPing(targets, inNewTab: true, started: !deferred)
            case .host(let host):
                if host.kind == .serial, !FileManager.default.fileExists(atPath: host.address) { continue }
                open(host: host, completeness: deferred ? .complete : .needsCompletion, deferred: deferred)
            }
            if let new = tabs.map(\.id).first(where: { !before.contains($0) }) { opened.append(new) }
        }
        guard let first = opened.first else { return nil }
        guard opened.count > 1 else { return first }
        // Every pane came back: the tab as it was. Else what did, as a grid.
        if opened.count == node.panes.count, let layout = TabRestore.layout(node, sessions: opened),
           book.arrange(layout) != nil { return first }
        book.gather(opened)
        return first
    }

    // MARK: Save Split… (6.1 (36), `SavedSplit`)

    /// A saved split's row ▸ Edit: its name is all there is to edit.
    @Published var renameSplitTarget: Host?

    func renameSplit(_ host: Host, to raw: String) {
        let name = HostStore.cleanGroupName(raw)
        guard !name.isEmpty, var current = store.groups.flatMap(\.hosts).first(where: { $0.id == host.id }) else { NSSound.beep(); return }
        current.name = name
        store.updateHost(current)
    }

    /// The tab whose panes Tabs ▸ Save Split… is naming.
    @Published var saveSplitTarget: SaveSplitRequest?

    struct SaveSplitRequest: Identifiable {
        let id = UUID()
        let split: SavedSplit
        /// The group it goes in: the first saved pane's.
        let groupID: UUID?
        /// Panes of the tab that a saved split does not hold (`TabRestore.savedSplit`).
        let leftOut: Int
    }

    /// Whether `session`'s tab has a split worth saving (two panes a saved split can hold).
    func canSaveSplit(of session: UUID) -> Bool { splitRequest(of: session) != nil }

    private func splitRequest(of session: UUID) -> SaveSplitRequest? {
        guard let workspace = book.workspace(containing: session), workspace.paneCount >= 2,
              let node = TabRestore.node(workspace.layout.root, pane: restorePane) else { return nil }
        let saved = store.groups.flatMap(\.hosts)
        guard let split = TabRestore.savedSplit(node, isSaved: { id in saved.contains { $0.id == id } }) else { return nil }
        let group = split.panes.compactMap(\.hostID).first.flatMap { id in store.groups.first { $0.hosts.contains { $0.id == id } }?.id }
        return SaveSplitRequest(split: split, groupID: group, leftOut: workspace.paneCount - split.panes.count)
    }

    /// Tab menu ▸ Save Split…: asks for a name; nothing is saved until then.
    func requestSaveSplit(of session: UUID) {
        guard let request = splitRequest(of: session) else { NSSound.beep(); return }
        saveSplitTarget = request
    }

    /// The name given: the split becomes a row — in the group of its first
    /// saved host, else the first group shown, else a new one.
    func saveSplit(_ request: SaveSplitRequest, named raw: String) {
        let name = HostStore.cleanGroupName(raw)
        guard !name.isEmpty else { NSSound.beep(); return }
        var host = Host(name: name, kind: .split, address: "", port: 0)
        host.split = request.split
        store.noteExplicitUserMutation()
        let shown = WorkspacePlan.load(UserDefaults.standard.data(forKey: WorkspacePlan.storageKey))
        let visible = shown.visibleRoots(shown.selection(UserDefaults.standard.string(forKey: WorkspacePlan.selectionKey), enabled: WorkspacePlan.isEnabled()), groups: store.groups)
        let fallback = GroupTree.children(of: nil, in: store.groups).first { visible?.contains($0.id) ?? true }?.id
        if let index = store.groups.firstIndex(where: { $0.id == (request.groupID ?? fallback) }) {
            store.groups[index].hosts.append(host)
        } else {
            let roots = Set(GroupTree.children(of: nil, in: store.groups).map(\.id))
            store.groups.append(HostGroup(name: store.uniqueGroupName(base: String(localized: "Splits")), hosts: [host]))
            WorkspaceDefaults.adoptNewRoots(since: roots, groups: store.groups)
        }
        store.save()
        if request.leftOut > 0 {
            let alert = SheepAlert()
            alert.messageText = String(localized: "Split saved")
            alert.informativeText = TabRestore.leftOutNote
            alert.addButton(withTitle: String(localized: "OK"))
            alert.sheepStyled().runModal()
        }
    }

    /// A saved split opened from the sidebar: one new tab, every pane connecting.
    private func openSavedSplit(_ host: Host) {
        guard let split = host.split else { refuseUnsupported(host); return }
        // Always its own tab: beside another pane (Open in Split, a drop on a
        // pane edge) the saved layout could not be arranged and fell to a grid.
        pendingPlacement = .newTab
        let saved = store.groups.flatMap(\.hosts)
        let node = TabRestore.node(split, saved: { id in saved.first { $0.id == id } }, endpoint: { kind, address, port, username in
            saved.first { $0.kind == kind && $0.address == address && $0.port == port && $0.username == username }
        })
        if let node, let first = openPanes(node, deferred: false) { selectedID = first }
    }

    /// A pane brought back at launch: its card with Connect, nothing dialled.
    private func awaitConnect(_ tab: SessionTab, header: ConnectionCardHeader, on terminalHost: SessionTerminalHost) {
        tab.awaitsConnect = true
        terminalHost.showConnectionWaiting(header) { [weak self, weak tab] in
            guard let self, let tab else { return }
            self.reconnect(tab: tab)
        }
    }

    var hasTabsAwaitingConnect: Bool { tabs.contains { $0.awaitsConnect } }

    /// Tab menu ▸ Connect All: every pane still waiting on its Connect.
    func connectAllWaiting() {
        let focus = selectedID
        for tab in tabs where tab.awaitsConnect { reconnect(tab: tab) }
        // Each reconnect takes the keyboard; leave it where it was when that pane is still there.
        if let focus, tabs.contains(where: { $0.id == focus }) { selectedID = focus }
    }

    /// File ▸ Open Files / a tab chip: a Files tab for the SSH tab's host.
    /// SSH tab chip ▸ Ping: its device's address into the Ping tab.
    func pingTab(_ tab: SessionTab) {
        guard case .ssh(let controller) = tab.content,
              let targets = PingPlan.addresses(for: controller.host.address) else { NSSound.beep(); return }
        openPing(targets)
    }

    /// The focused SSH tab's device, as Open File… offers it.
    var selectedSSHHost: Host? {
        guard case .ssh(let controller)? = selectedTab?.content else { return nil }
        return controller.hostToKeep
    }

    func openFilesForSelectedTab() {
        guard let tab = selectedTab, case .ssh(let controller) = tab.content else { NSSound.beep(); return }
        pendingPlacement = .tabAfter(tab.id)
        openFiles(controller.hostToKeep, proto: FilesPlan.sshHostProto, session: controller)
        pendingPlacement = .newTab
    }

    var canOpenFilesForSelectedTab: Bool {
        if case .ssh? = selectedTab?.content { return true }
        return false
    }

    /// RDP and VNC. The login is resolved as an SSH session's is (credential, Keychain, this run's cache), else the
    /// tab's card asks.
    private func openDesktop(_ target: Host, completeness: HostCompleteness, password typed: String?, deferred: Bool) {
        // Recents after the saved hosts: a login saved for a host that is in no group is found by its recent.
        var host = target.completed(from: store.groups.flatMap(\.hosts) + store.recents.filter { credentialStore.credential(for: $0.credentialID) != nil }, when: completeness)
        if let credential = host.credentialID.flatMap({ credentialStore.credential(for: $0) }), !credential.username.isEmpty { host.username = credential.username }
        let controller = DesktopTabController(host: host, password: typed)
        controller.savedLogin = { [weak self] host in
            guard let self else { return (nil, nil) }
            let credential = host.credentialID.flatMap { self.credentialStore.credential(for: $0) }, user = credential?.username ?? ""
            // Dialled directly, whatever its group: the key has no route.
            return (user, credential.flatMap { self.credentialStore.password(for: $0) }
                ?? self.passwordCache[SessionPasswordKey.key(user: user.isEmpty ? host.username : user, address: host.address, port: host.port, via: [])])
        }
        controller.onSave = { [weak self] host, password in self?.saveDesktopLogin(host, password: password) }
        controller.onRefused = { [weak self] host in
            self?.passwordCache.removeValue(forKey: SessionPasswordKey.key(user: host.username, address: host.address, port: host.port, via: []))
        }
        let tab = SessionTab(content: .desktop(controller), title: host.name.isEmpty ? host.address : host.name)
        controller.onStatus = { [weak tab] status in tab?.statusInfo = status }
        controller.onCloseTab = { [weak self, weak tab] in
            guard let self, let tab else { return }
            self.close(tab: tab)
        }
        controller.onFocus = { [weak self, weak tab] in
            guard let self, let tab, self.selectedID != tab.id else { return }
            self.selectedID = tab.id
        }
        controller.onConnected = { [weak self, weak tab] host, password in
            guard let self else { return }
            tab?.wasConnected = true
            if let password { self.rememberSessionPassword(password, forUser: host.username, host: host, route: []) }
            if password?.isEmpty != false, tab?.didNoteRecent != true { self.store.noteRecent(host) }
            tab?.didNoteRecent = true
        }
        if attach(tab) { selectedID = tab.id }
        if deferred {
            tab.awaitsConnect = true
            controller.wait { [weak self, weak tab] in
                guard let self, let tab else { return }
                self.reconnect(tab: tab)
            }
        } else { controller.connect() }
    }

    /// Save on a desktop's login card. The password goes to the vault, the saved host (if there is one) to the credential.
    private func saveDesktopLogin(_ host: Host, password: String) -> UUID {
        let saved = store.groups.flatMap(\.hosts), user = host.username
        let owner = DesktopPlan.owner(of: host, user: user, in: saved) { h in
            let name = credentialStore.credential(for: h.credentialID)?.username ?? ""; return name.isEmpty ? h.username : name }
        let credential = credentialStore.credential(for: owner?.credentialID ?? host.credentialID)
        let elsewhere = credential.map { DesktopPlan.usedElsewhere($0, by: saved + store.recents, than: host, owner: owner?.id, user: user) } ?? false
        let id: UUID
        switch DesktopPlan.keep(user: user, credential: credential, usedElsewhere: elsewhere) {
        case .update(let known):
            id = known
            // Other tabs must not go on with the old one.
            if Keychain.setPassword(password, for: known) { forgetCachedPasswords(forCredential: known) } else if let credential { CredentialStore.reportKeychainFailure(for: credential) }
        case .add:
            id = credentialStore.add(name: host.name.isEmpty ? host.address : host.name, username: user, password: password).id
        }
        if let owner, let signed = DesktopPlan.signed(owner, user: user, credential: id) { store.updateHost(signed) }
        return id
    }

    private func openWeb(_ host: Host) {
        let controller = WebTabController(host: host)
        let tab = SessionTab(content: .web(controller), title: host.name)
        controller.onTitleChange = { [weak tab] title in tab?.title = title }
        controller.onStatus = { [weak tab] status in tab?.statusInfo = status }
        controller.onFavicon = { [weak tab] image in tab?.favicon = image }
        controller.onFocus = { [weak self, weak tab] in
            guard let self, let tab, self.selectedID != tab.id else { return }
            self.selectedID = tab.id
        }
        controller.onOpenInNewTab = { [weak self, weak tab, weak controller] url in
            guard let self, let tab, let controller, self.tabs.contains(where: { $0.id == tab.id }),
                  let host = Host.webTab(opening: url.absoluteString, from: controller.hostForNewTabs) else { return }
            self.pendingPlacement = .tabAfter(tab.id)
            self.open(host: host)
            self.pendingPlacement = .newTab
        }
        controller.onFirstLoad = { [weak self, weak tab] in
            guard let self, let tab, !tab.didNoteRecent else { return }
            tab.didNoteRecent = true
            tab.wasConnected = true
            if case .web(let controller) = tab.content {
                let entry = controller.recentEntry
                // A search-results page is not a place: its address is the query.
                guard !WebAddress.isSearchResultsURL(entry.address) else { return }
                controller.notedRecentName = entry.name
                self.store.noteRecent(entry)
            }
        }
        controller.onRecentRename = { [weak self, weak controller] in
            guard let self, let controller else { return }
            let entry = controller.recentEntry
            guard !WebAddress.isSearchResultsURL(entry.address) else { return }
            controller.notedRecentName = entry.name
            self.store.noteRecent(entry)
        }
        if attach(tab) { selectedID = tab.id }
        controller.start()
    }

    /// A host whose kind this build does not know (`ConnectionKind
    /// .unsupported`): said once, nothing opened.
    func refuseUnsupported(_ host: Host) {
        let alert = SheepAlert()
        alert.messageText = String(localized: "“\(Self.sanitizedForDialog(host.name))” can’t be opened here")
        alert.informativeText = String(localized: "It was made by a newer SheepTerm (kind “\(Self.sanitizedForDialog(host.unknownKind ?? "?"))”). It is kept as it is.")
        alert.addButton(withTitle: String(localized: "OK"))
        alert.sheepStyled().runModal()
    }

    /// Snippets menu: type a saved command into the current tab, the way a
    /// paste does (Safe Paste asks about a multi-line one).
    func sendSnippet(_ snippet: Snippet) {
        guard let tab = selectedTab else { NSSound.beep(); return }
        sendSnippet(snippet, into: tab.id)
    }

    /// Whether a snippet has somewhere to go: a terminal tab is current.
    var canSendSnippet: Bool { selectedTab.flatMap { terminalHost(of: $0) } != nil }

    func openSnippetPicker() {
        guard canSendSnippet, let tab = selectedTab else { NSSound.beep(); return }
        snippetPick = SnippetPickRequest(tabID: tab.id)
    }

    func sendSnippet(_ snippet: Snippet, into tabID: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabID }), let host = terminalHost(of: tab) else { NSSound.beep(); return }
        guard SnippetVariables.hasPlaceholders(snippet.text) else {
            guard snippet.hasCommand else { NSSound.beep(); return }
            host.sendCommand(snippet.payload)
            return
        }
        // {{name}} / {{name=default}}: ask first, then send to the tab that
        // was current when the menu item was chosen (if it is still there).
        snippetVariables = SnippetVariablesRequest(title: snippet.name, template: snippet.text) { [weak self] filled in
            guard let self, let tab = self.tabs.first(where: { $0.id == tabID }),
                  let host = self.terminalHost(of: tab) else { NSSound.beep(); return }
            var out = snippet
            out.text = filled
            guard out.hasCommand else { NSSound.beep(); return }
            host.sendCommand(out.payload)
        }
    }

    // MARK: - Command history (5.0 (1))

    /// The history key for a session being opened (nil = local shell).
    func historyKey(for host: Host) -> String? {
        CommandHistory.key(kind: host.kind, savedID: savedHost(id: host.id) != nil ? host.id : nil,
                           username: host.username, address: host.address, port: host.port)
    }

    private func historyKey(of tab: SessionTab) -> String? {
        terminalHost(of: tab)?.historyKey
    }

    /// Whether Session history has anything to act on: a remote tab is current.
    var canUseCommandHistory: Bool {
        selectedTab.flatMap { historyKey(of: $0) } != nil
    }

    /// ⌘Y: the picker for the current tab's host.
    func openCommandHistory() {
        guard let tab = selectedTab, let key = historyKey(of: tab) else { NSSound.beep(); return }
        historyRequest = HistoryRequest(tabID: tab.id, key: key, title: tab.title)
    }

    /// Types the picked line into the tab WITHOUT Return — the user runs it.
    func typeHistoryCommand(_ command: String, into tabID: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabID }), let host = terminalHost(of: tab) else { NSSound.beep(); return }
        // One line, controls out: a history file is data from disk.
        let line = CommandSendPlan.oneLine(command)
        guard !line.isEmpty else { return }
        host.sendCommand(line)
        focusActiveTerminal()
    }

    func clearCommandHistoryForCurrentHost() {
        guard let tab = selectedTab, let key = historyKey(of: tab) else { NSSound.beep(); return }
        clearCommandHistory(key: key, title: tab.title)
    }

    /// Asks, then removes what is filed under `key`; `title` names the host.
    func clearCommandHistory(key: String, title: String) {
        let count = historyStore.commands(for: key).count
        let alert = SheepAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Remove command history for “\(title)”?")
        alert.informativeText = count == 0 ? String(localized: "There is nothing saved for this host.")
            : String(localized: "\(count) saved commands for this host will be removed. Other hosts are not touched.")
        // Cancel first, so Return cannot remove the history by accident (the
        // rule every other delete alert here follows).
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.addButton(withTitle: String(localized: "Remove History"))
        guard alert.sheepStyled().runModal() == .alertSecondButtonReturn else { return }
        historyStore.clear(key)
    }

    /// The Safe Paste owner of a tab — every session kind has one.
    private func terminalHost(of tab: SessionTab) -> SessionTerminalHost? {
        switch tab.content {
        case .local(let controller): return controller.terminalHost
        case .ssh(let controller): return controller.terminalHost
        case .serial(let controller): return controller.terminalHost
        case .web, .files, .ping, .desktop: return nil
        }
    }

    /// Broadcast: one payload per ticked tab (`BroadcastPlan.sends`). Returns
    /// how many tabs took it — a tab that closed between the tick and the
    /// Send is simply skipped.
    @discardableResult
    func broadcast(_ sends: [(id: UUID, payload: String)], confirmed: Bool = false) -> Int {
        var count = 0
        for send in sends {
            guard let tab = tabs.first(where: { $0.id == send.id }), takesBroadcast(tab) else { continue }
            // Counted only when the bytes went out: a veto (Safe Paste, a
            // session that refused) is not a send.
            if terminalHost(of: tab)?.sendCommand(send.payload, confirmed: confirmed) == true { count += 1 }
        }
        return count
    }

    /// Broadcast, several commands (6.1 (46)): the same lines to each tab,
    /// every tab pacing them against its own device. Returns the tabs that
    /// started — one that is busy (a paste running, a held Return) is skipped.
    /// Whether a tab TOOK the first line shows one turn later, when its pacer
    /// has sent it: a refusal ends the run (`takingLines`).
    func broadcastLines(_ lines: [String], to ids: [UUID]) -> [UUID] {
        var started: [UUID] = []
        for id in ids {
            guard let tab = tabs.first(where: { $0.id == id }), takesBroadcast(tab) else { continue }
            if terminalHost(of: tab)?.sendPacedLines(lines) == true { started.append(id) }
        }
        return started
    }

    /// The tabs whose lines (a Broadcast's, a Safe Paste's) are still going out.
    var takingLines: Set<UUID> {
        Set(tabs.lazy.filter { self.terminalHost(of: $0)?.isPacingPaste == true }.map(\.id))
    }

    /// A broadcast is for devices this Mac is connected to: never a local
    /// shell (`BroadcastSheet` lists none).
    private func takesBroadcast(_ tab: SessionTab) -> Bool {
        switch tab.content {
        case .ssh: return true
        case .serial(let controller): return !controller.isShared
        case .local, .web, .files, .ping, .desktop: return false
        }
    }

    /// The status bar's baud menu on a serial tab (5.0 (39)).
    func setBaud(_ baud: Int, for tab: SessionTab) {
        guard case .serial(let controller) = tab.content else { return }
        controller.setBaud(baud)
        // A closed port only records the choice: no status line follows to
        // redraw the status bar's speed, so say it changed.
        tab.objectWillChange.send()
    }

    /// Edit → Send Break (⌃⌥B). Consoles only: a break is a line condition
    /// (on telnet, IAC BRK — a console server puts it on the line behind it);
    /// SSH and a local shell have no line to put it on.
    func sendBreak() {
        guard case .serial(let controller)? = selectedTab?.content else { return }
        controller.sendBreak()
    }

    /// Edit → Send File via XMODEM… (5.0 (22)): a serial console only.
    /// The protocol is picked in the open panel and remembered.
    func sendFileViaXModem() {
        guard case .serial(let controller)? = selectedTab?.content else { return }
        guard !controller.isTransferring, !controller.isShared else { NSSound.beep(); return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Send")
        let modes: [XModemSender.Mode] = [.xmodem, .xmodem1K, .ymodem]
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        for mode in modes { popup.addItem(withTitle: SerialTerminalController.modeLabel(mode)) }
        popup.selectItem(at: min(max(UserDefaults.standard.integer(forKey: "xmodemMode"), 0), modes.count - 1))
        popup.toolTip = String(localized: "XMODEM for ROMMON / BootROM; XMODEM-1K or YMODEM when the device offers it")
        popup.sizeToFit()
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: popup.frame.width + 40, height: popup.frame.height + 16))
        popup.setFrameOrigin(NSPoint(x: 20, y: 8))
        accessory.addSubview(popup)
        panel.accessoryView = accessory
        panel.isAccessoryViewDisclosed = true
        let finish = { [weak controller] (response: NSApplication.ModalResponse) in
            guard response == .OK, let url = panel.url, let controller else { return }
            let index = popup.indexOfSelectedItem
            UserDefaults.standard.set(index, forKey: "xmodemMode")
            controller.sendFile(url, mode: modes[max(0, min(index, modes.count - 1))])
        }
        if let window = controller.terminalView.window {
            panel.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(panel.runModal())
        }
    }

    /// Whether the menu item above has anything to act on: a console tab
    /// whose line no transfer owns (XMODEM or ZMODEM — a break inside one
    /// corrupts it, and on a router can mean ROMMON).
    var canSendBreak: Bool {
        if case .serial(let controller)? = selectedTab?.content { return controller.canSendBreak }
        return false
    }

    /// A console tab: the cable, or telnet (binary mode is asked for first —
    /// a console server's line to a ROMMON) — and no transfer on its line.
    var canSendFileViaXModem: Bool {
        if case .serial(let controller)? = selectedTab?.content { return !controller.isTransferring && !controller.isShared }
        return false
    }

    /// SSH/serial tabs that are still up — what a quit would actually cut.
    /// A tab with no status yet is mid-connect, which counts: killing it
    /// loses the session just the same.
    var liveRemoteSessions: [SessionTab] {
        tabs.filter { tab in
            switch tab.content {
            case .local, .web: return false
            // A Files tab counts while a transfer is queued or moving.
            case .files(let controller): return controller.busyTransfers > 0
            // The desktop itself goes on over there: closing the app only looks away.
            case .ping, .desktop: return false
            case .serial(let controller) where controller.isShared: return false
            case .ssh, .serial:
                // Brought back at launch and never connected: nothing to cut.
                if tab.awaitsConnect { return false }
                guard let status = tab.statusInfo else { return true }
                return !status.hasPrefix("disconnected")
            }
        }
    }

    /// Home ▸ Console (6.1 (8)): that cable's console — the tab that holds it,
    /// else a new one at its usual speed (the saved host on it, or the cable's rule).
    func openConsole(path: String) {
        let port = SerialArrival.calloutPath(path)
        if let tab = tabs.first(where: {
            if case .serial(let controller) = $0.content { return !controller.isTelnet && SerialArrival.calloutPath(controller.host.address) == port }
            return false
        }) {
            selectedID = tab.id
            DispatchQueue.main.async { [weak self] in self?.focusActiveTerminal() }
            return
        }
        open(host: SerialArrival.host(for: path, saved: store.groups.flatMap(\.hosts), usb: SerialWatcher.usbDevice(at: path)))
    }

    /// The Logs window's double-click (6.1): the log in a new read-only tab.
    func openLog(_ url: URL) {
        let controller = LocalTerminalController()
        let tab = SessionTab(content: .local(controller), title: url.deletingPathExtension().lastPathComponent)
        if attach(tab) { selectedID = tab.id }
        controller.showLog(at: url)
        bringMainWindowForward()
    }

    /// The Logs window opens things that live on the MAIN window (a tab, the
    /// Search Logs sheet): it comes forward first, or they appear behind.
    func bringMainWindowForward() {
        NSApp.activate()
        NSApp.orderedWindows.first { isMainTerminalWindow($0) }?.makeKeyAndOrderFront(nil)
    }

    func newLocalTab() {
        // A new local tab always starts in the home directory (iTerm2's
        // default, the user's choice in 4.1 (37)). It used to inherit the
        // active tab's cwd from OSC 7 — but OSC 7 is just bytes in the
        // stream, so a remote host reached by `ssh` inside a local tab could
        // pick the directory the NEXT local shell started in. The process cwd
        // is set to home once in init and nothing changes it any more.
        let controller = LocalTerminalController()
        let shellName = (LocalTerminalController.userShell() as NSString).lastPathComponent
        let tab = SessionTab(content: .local(controller), title: String(localized: "\(shellName) — This Mac"))
        controller.onTitleChange = { [weak tab] title in
            guard let tab, !title.isEmpty else { return }
            // An OSC title can be as long as the parser's payload cap; the
            // chip and every pane header measure it on each layout.
            tab.title = String(title.prefix(256))
        }
        controller.onExit = { [weak self, weak tab] _ in
            guard let self, let tab else { return }
            self.close(tab: tab)
        }
        if attach(tab) { selectedID = tab.id }
        controller.start()
    }

    /// The one way in for a connection. `completeness` says whether `host` is
    /// an ANSWER (every field is what the user chose, nil included) or a
    /// TARGET (a recents row, a sidebar entry, a typed `user@host`) whose
    /// missing credential/cipher/family may be filled from the saved host on
    /// the same endpoint — see `HostCompleteness`. The default is the
    /// historical behaviour; Quick Connect's Connect button and a reconnect
    /// are the callers that say `.complete`.
    func open(host: Host, completeness: HostCompleteness = .needsCompletion,
              password overridePassword: String? = nil, serialLog: Bool? = nil,
              reusingLogger: SessionLogger? = nil, promptName carriedPromptName: String? = nil,
              askPasswordFor refused: RefusedLogin? = nil, refusedPasswords: RefusedPasswords = .init(), deferred: Bool = false) {
        if let raw = host.filesProto, let proto = RemoteEndpoint.Proto(rawValue: raw) {
            openFiles(host, proto: proto)
            return
        }
        if let targets = host.pingTargets {
            openPing(targets)
            return
        }
        switch host.kind {
        case .local:
            newLocalTab()
        case .web:
            openWeb(host)
        case .rdp, .vnc:
            openDesktop(host, completeness: completeness, password: overridePassword, deferred: deferred)
        case .unsupported:
            refuseUnsupported(host)
        case .split:
            openSavedSplit(host)
        case .ssh:
            // A target inherits credential/username/cipher/family from the
            // saved host on the same endpoint; an answer is taken as it is.
            // The rule itself is `Host.completed`, out where Tests/tests can
            // run it — it decides which password a session authenticates with.
            var host = host.completed(from: store.groups.flatMap(\.hosts), when: completeness)
            let credential = host.credentialID.flatMap { credentialStore.credential(for: $0) }
            // The credential names the login its password belongs to, so it
            // wins over a username stored beside it — not only when that one
            // is empty. Both forms now save the pair together, but hosts.json
            // still holds entries written while Edit Host paired a new
            // credential with the old username, and connecting as one
            // identity with another's password fails in the least readable
            // way there is: "Access denied" from a name that is spelled right.
            if let credential, !credential.username.isEmpty {
                host.username = credential.username
            }
            // Try Again after a refused login (5.0 (19)): that login's
            // password is ASKED — neither the saved credential's nor the
            // cache's, one of which the server just refused. The credential
            // itself is left alone (nothing overwrites it silently).
            let password = refused == .target ? nil : refusedPasswords.first(
                of: overridePassword, credential.flatMap { credentialStore.password(for: $0) }, cachedPassword(for: host), user: host.username)
            // Jump host (4.2 (4)): the bastion's login is resolved the same
            // way — its credential names the user, its password comes from
            // the Keychain or the session cache, else the worker prompts.
            // 4.2 (9): or a TYPED bastion (`Host.jumpSpec`) — no credential,
            // so the session cache or the prompt. Precedence and the one-hop
            // rule live in `JumpTarget.resolve` (Models, harness-tested).
            // 6.1 (34): or several hops — a bastion behind a bastion, a typed
            // list `a,b` — every one resolved the same way (`JumpTarget.route`,
            // first hop first); the last is `jump`, the rest ride in `keys`.
            var jump: JumpHop?
            var jumpUnresolved = false
            // The credentials' SSH keys (6.1) ride along; a key is offered
            // before the agent's, and a refused password has nothing to do with it.
            var keys = SessionKeys()
            if let credential, var key = credentialStore.key(for: credential) {
                key.certificate = credential.certificate
                keys.target = (key, credential.name)
            }
            // Try Again after a refused hop asks for THAT hop's password only.
            let refusedEndpoint = refusedJumpEndpoint
            refusedJumpEndpoint = nil
            var jumpKeys: [(endpoint: String, key: String, user: String, password: String?)] = []
            /// The hops' endpoints, first hop first: what a typed password is filed under.
            var passwordRoute: [String] = []
            if let route = JumpTarget.route(host: host, saved: store.groups.flatMap(\.hosts), groups: store.groups) {
                var steps: [JumpStep] = route.map { hop in
                    var bastion = hop.host
                    let bastionCredential = hop.saved ? bastion.credentialID.flatMap { credentialStore.credential(for: $0) } : nil
                    if let bastionCredential, !bastionCredential.username.isEmpty {
                        bastion.username = bastionCredential.username
                    }
                    let endpoint = SessionPasswordKey.endpoint(bastion.address, bastion.port)
                    let cacheKey = SessionPasswordKey.key(user: bastion.username, address: bastion.address, port: bastion.port, via: passwordRoute)
                    passwordRoute.append(endpoint)
                    let asked = refused == .jumpHost && (refusedEndpoint == nil || refusedEndpoint == "\(bastion.address):\(bastion.port)")
                    // A typed hop with no username: the worker's prompt asks,
                    // and `rememberJumpPassword` caches what worked under the
                    // name typed there.
                    let hopPassword = asked || (!hop.saved && bastion.username.isEmpty) ? nil
                        : refusedPasswords.first(of: bastionCredential.flatMap { credentialStore.password(for: $0) }, passwordCache[cacheKey],
                                                 user: bastion.username, hop: endpoint)
                    jumpKeys.append((endpoint, cacheKey, bastion.username, hopPassword))
                    var step = JumpStep(hop: JumpHop(host: bastion.address, port: bastion.port, username: bastion.username,
                                                     password: hopPassword,
                                                     cipherPolicy: hop.saved ? JumpHop.CipherPolicy(rawValue: (bastion.cipherMode ?? .auto).rawValue) ?? .auto : .auto))
                    if hop.saved {
                        step.authMethod = bastion.authMethod ?? .automatic
                        if let bastionCredential, var key = credentialStore.key(for: bastionCredential) {
                            key.certificate = bastionCredential.certificate
                            step.identity = key
                            step.identityName = bastionCredential.name
                        }
                    }
                    return step
                }
                if let last = steps.popLast() {
                    jump = last.hop
                    keys.jumpAuthMethod = last.authMethod
                    if let key = last.identity { keys.jump = (key, last.identityName) }
                    keys.earlierJumps = steps
                }
            } else {
                // A deleted saved bastion, a typed one that does not parse, a
                // route that loops or is too long: reported in the tab, never bypassed.
                jumpUnresolved = true
            }
            let controller = SSHTerminalController(host: host, password: password, keys: keys, jump: jump,
                                                   jumpUnresolved: jumpUnresolved, reusingLogger: reusingLogger)
            // A refused start password is not offered again from the session
            // cache (a saved credential is the user's to edit — never
            // rewritten here). The key is the one it was looked up under.
            controller.passwordRoute = passwordRoute
            controller.refusedPasswords = refusedPasswords
            let targetKey = SessionPasswordKey.key(user: host.username, address: host.address, port: host.port, via: passwordRoute)
            controller.onConfiguredPasswordRefused = { [weak self, weak controller] side in
                guard let self else { return }
                switch side {
                case .target:
                    self.passwordCache.removeValue(forKey: targetKey)
                    if let controller { controller.refusedPasswords.note(user: controller.host.username, password: password) }
                case .jumpHost:
                    // The hop that refused it, of several; all of them when the worker did not say.
                    let refusedHop = controller?.configuredRefusedJump.map { SessionPasswordKey.endpoint($0.host, $0.port) }
                    for hop in jumpKeys where refusedHop.map({ hop.endpoint == $0 }) ?? true {
                        self.passwordCache.removeValue(forKey: hop.key)
                        controller?.refusedPasswords.note(user: hop.user, password: hop.password, hop: hop.endpoint)
                    }
                }
            }
            controller.terminalHost.historyKey = historyKey(for: host)
            let tab = SessionTab(content: .ssh(controller), title: host.name)
            // The failure card's Try Again: the same tab, a fresh connection.
            controller.onTryAgain = { [weak self, weak tab, weak controller] refused in
                guard let self, let tab else { return }
                self.refusedJumpEndpoint = controller?.refusedJump.map { "\($0.host):\($0.port)" }
                self.reconnect(tab: tab, askPasswordFor: refused)
            }
            if let carriedPromptName { controller.carryPromptName(carriedPromptName) }
            adoptPromptName(carriedPromptName, original: host.name, for: tab)
            controller.onPromptName = { [weak self, weak tab] name in
                guard let tab else { return }
                self?.adoptPromptName(name, original: host.name, for: tab)
            }
            tab.highlightVendor = host.highlightVendor
            // A saved host with an explicit family is the user's choice —
            // passive detection must never override it. But `.auto` (nil OR a
            // stored literal `auto`, which recents.json carries) is NOT a
            // choice: it means "detect for me", so it must leave detection
            // armed. Only a concrete family suppresses.
            if let v = host.vendor, v != .auto {
                tab.vendorManuallyChosen = true
                controller.suppressVendorDetection()
            }
            // Passive detection names a family via the AUTO path: it sets the
            // tab's vendor (one repaint) without marking it a manual choice.
            controller.onVendorDetected = { [weak tab] detected in
                guard let tab, !tab.vendorManuallyChosen else { return }
                tab.highlightVendor = detected
            }
            tab.highlightEnabled = UserDefaults.standard.object(forKey: "highlightDefault") as? Bool ?? true
            controller.onForwards = { [weak tab] states in tab?.forwards = states }
            controller.onStatus = { [weak tab, weak self] status in
                guard let tab else { return }
                tab.statusInfo = status
                if status.hasPrefix("ssh2") {
                    tab.wasConnected = true
                    // Note the recent only AFTER the connect succeeded —
                    // noting it at open() time recorded hosts that never
                    // connected. Password auth already noted it via
                    // rememberSessionPassword, so this covers key-only
                    // auth; didNoteRecent keeps it to one write per connect.
                    if !tab.didNoteRecent,
                       case .ssh(let sshController) = tab.content,
                       !sshController.didAuthenticateWithPassword {
                        tab.didNoteRecent = true
                        // The controller's copy carries a username typed at
                        // the prompt; the one captured here may be empty.
                        self?.store.noteRecent(sshController.host)
                    }
                    // "ssh2" means auth succeeded, but the device may still
                    // refuse the shell (VTY full) — resetting attempts here
                    // would loop a 2 s reconnect forever. Reset only if this
                    // session is still alive 30 s later (a dropped one shows
                    // "disconnected"; a reconnected one is a new tab id).
                    let tabID = tab.id
                    DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
                        guard let current = self?.tabs.first(where: { $0.id == tabID }),
                              current.statusInfo?.hasPrefix("ssh2") == true else { return }
                        current.autoReconnectAttempts = 0
                    }
                } else if status == "disconnected" {
                    self?.scheduleAutoReconnect(for: tab)
                }
            }
            if attach(tab) { selectedID = tab.id }
            if deferred { awaitConnect(tab, header: controller.cardHeader, on: controller.terminalHost) } else { controller.start() }
        case .serial, .telnet:
            // A telnet session is a console line over TCP: the same controller,
            // with `TelnetWorker` under it (see ConsoleWorker).
            let controller = SerialTerminalController(host: host, reusingLogger: reusingLogger)
            controller.logOverride = serialLog
            controller.terminalHost.historyKey = historyKey(for: host)
            let tab = SessionTab(content: .serial(controller), title: host.name)
            if let carriedPromptName { controller.carryPromptName(carriedPromptName) }
            adoptPromptName(carriedPromptName, original: host.name, for: tab)
            controller.onPromptName = { [weak self, weak tab] name in
                guard let tab else { return }
                self?.adoptPromptName(name, original: host.name, for: tab)
            }
            tab.highlightVendor = host.highlightVendor
            // A saved host with an explicit family is the user's choice —
            // passive detection must never override it. But `.auto` (nil OR a
            // stored literal `auto`, which recents.json carries) is NOT a
            // choice: it means "detect for me", so it must leave detection
            // armed. Only a concrete family suppresses.
            if let v = host.vendor, v != .auto {
                tab.vendorManuallyChosen = true
                controller.suppressVendorDetection()
            }
            // Passive detection names a family via the AUTO path: it sets the
            // tab's vendor (one repaint) without marking it a manual choice.
            controller.onVendorDetected = { [weak tab] detected in
                guard let tab, !tab.vendorManuallyChosen else { return }
                tab.highlightVendor = detected
            }
            // A transfer took or gave back the line: Send Break / Send File
            // read it (`canSendBreak`).
            controller.onLineOwnerChanged = { [weak self] in self?.objectWillChange.send() }
            // The wrong-speed hint's Try: the status bar menu's path.
            controller.onTryBaud = { [weak self, weak tab] baud in
                guard let self, let tab else { return }
                self.setBaud(baud, for: tab)
            }
            tab.highlightEnabled = UserDefaults.standard.object(forKey: "highlightDefault") as? Bool ?? true
            controller.onStatus = { [weak tab, weak self, weak controller] status in
                guard let tab else { return }
                tab.statusInfo = status
                // The port is open only when this status arrives — note the
                // recent now, not at open() time; a failed open must not be
                // recorded (and must not be written twice).
                let livePrefix = host.kind == .telnet ? "telnet ·" : "serial ·"
                if host.kind == .telnet, status.hasPrefix(livePrefix) {
                    tab.wasConnected = true
                    if !tab.didNoteRecent { self?.store.noteRecent(host) }
                    tab.didNoteRecent = true
                    let tabID = tab.id
                    DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
                        guard let current = self?.tabs.first(where: { $0.id == tabID }),
                              current.statusInfo?.hasPrefix(livePrefix) == true else { return }
                        current.autoReconnectAttempts = 0
                    }
                } else if status.hasPrefix(livePrefix) {
                    tab.wasConnected = true
                    var current = host
                    current.port = controller?.host.port ?? host.port
                    switch SerialArrival.recentStep(didNote: tab.didNoteRecent, noted: tab.notedSerialBaud, baud: current.port) {
                    case .note?: self?.store.noteRecent(current)
                    case .move(let from)?: self?.store.noteRecent(current, replacingPort: from)
                    case nil: break
                    }
                    tab.didNoteRecent = true
                    tab.notedSerialBaud = current.port
                    // Same 30 s rule as SSH: a port that opens and dies right
                    // back (half-seated cable, switch rebooting) must not
                    // reset the attempt counter, or the retries never stop.
                    let tabID = tab.id
                    DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
                        guard let current = self?.tabs.first(where: { $0.id == tabID }),
                              current.statusInfo?.hasPrefix("serial ·") == true else { return }
                        current.autoReconnectAttempts = 0
                    }
                } else if status == "disconnected" {
                    // A console cable pulled mid-reboot is exactly what
                    // auto-reconnect is for; the EBUSY retry in SerialWorker
                    // covers the moment the old descriptor is still open.
                    self?.scheduleAutoReconnect(for: tab)
                }
            }
            if attach(tab) { selectedID = tab.id }
            if deferred {
                let name = host.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let endpoint = host.kind == .telnet ? "Telnet \(host.address):\(host.port)" : "\(host.address) · \(host.port)"
                let title = SSHWorker.printable(name.isEmpty ? host.address : name)
                awaitConnect(tab, header: ConnectionCardHeader(title: title, subtitle: SSHWorker.printable(endpoint)),
                             on: controller.terminalHost)
            } else {
                controller.start()
            }
        }
    }

    /// "host:port" of the hop whose login was refused, from the failure
    /// card's Try Again to the `open` it starts (read once there).
    private var refusedJumpEndpoint: String?

    /// A jump host's accepted password: cached for the bastion's endpoint
    /// only. No recent, no username change — the tab's host is the target.
    /// `route` = the session's hops (`SSHTerminalController.passwordRoute`).
    func rememberJumpPassword(_ password: String, forUser user: String, address: String, port: Int, route: [String]) {
        guard !password.isEmpty,
              let via = SessionPasswordKey.hops(before: SessionPasswordKey.endpoint(address, port), in: route) else { return }
        passwordCache[SessionPasswordKey.key(user: user, address: address, port: port, via: via)] = password
    }

    /// The password typed for `host` this session, over the route it would
    /// take now. A route that cannot be followed has none.
    private func cachedPassword(for host: Host) -> String? {
        guard let route = JumpTarget.route(host: host, saved: store.groups.flatMap(\.hosts), groups: store.groups) else { return nil }
        let via = route.map { SessionPasswordKey.endpoint($0.host.address, $0.host.port) }
        return passwordCache[SessionPasswordKey.key(user: host.username, address: host.address, port: host.port, via: via)]
    }

    func rememberSessionPassword(_ password: String, forUser user: String, host: Host, route: [String]) {
        guard !password.isEmpty else { return }
        passwordCache[SessionPasswordKey.key(user: user, address: host.address, port: host.port, via: route)] = password
        var resolved = host
        resolved.username = user
        store.noteRecent(resolved)
    }

    func openQuickConnect(_ kind: ConnectionKind) {
        quickConnect = QuickConnectRequest(kind: kind)
    }

    /// ≡ → Add Host…: one SSH host into a group, no session.
    func openAddHost(inGroup group: HostGroup? = nil, jumpServer: Bool = false, via: UUID? = nil) {
        quickConnect = QuickConnectRequest(kind: .ssh, addOnly: true,
                                           groupName: group.map { GroupTree.shownPath(of: $0.id, in: store.groups) },
                                           jumpServer: jumpServer, jumpVia: via)
    }

    /// Saves without connecting (Add Host…). Same door as Quick Connect's
    /// "Save session to group", so the duplicate rule is the same.
    struct NewCredential {
        var name: String
        var username: String
        var password: String
    }

    /// `formSetsBadge` / `formSetsEnvironment`: whether the form that built
    /// `host` could set those (an Add Host badge menu, the Environment row);
    /// when it could not, an existing entry keeps its own (Fable round 3).
    /// `onSaved` runs with the saved entry once it really holds what was
    /// entered — at once, or after "Update Saved Host"; never on Keep.
    func addHost(_ host: Host, toGroupNamed groupName: String, newCredential: NewCredential? = nil,
                 formSetsBadge: Bool = false, formSetsEnvironment: Bool = false,
                 onSaved: ((Host) -> Void)? = nil) {
        let make: (() -> UUID?)? = newCredential.map { pending in
            { [weak self] in
                self?.credentialStore.add(name: pending.name, username: pending.username, password: pending.password).id
            }
        }
        saveSession(host: host, toGroupNamed: groupName, addOnly: true, makeCredential: make,
                    formSetsBadge: formSetsBadge, formSetsEnvironment: formSetsEnvironment, onSaved: onSaved)
    }

    /// Opens the Known Hosts sheet, optionally filtered (a host name finds
    /// hashed entries too — see `KnownHostsEditor.matches`).
    func openKnownHosts(search: String = "") {
        knownHostsRequest = KnownHostsRequest(search: search)
    }

    /// Opens an ad-hoc connection; when `groupName` is given the session is
    /// also saved into that sidebar group (created if needed). A password
    /// typed in the form is used for this session even when not saved.
    func connectQuick(host: Host, saveTo groupName: String?, password: String? = nil, serialLog: Bool? = nil) {
        if let groupName {
            saveSession(host: host, toGroupNamed: groupName)
        }
        // `.complete`: the form answered every question. "Enter manually" with
        // no password means ask me, "Auto" means detect — neither is a hole to
        // fill from a saved host on the same endpoint, which is what happened
        // when nil meant both (recheck finding 3: the session came up on the
        // saved Cisco host's credential with detection off, and the Update
        // Saved Host prompt ran a turn later and could not have fixed it).
        open(host: host, completeness: .complete, password: password, serialLog: serialLog)
        collapseSidebar()
    }

    /// The "Save session to group" half of Quick Connect.
    ///
    /// The duplicate check used to compare address+port+username and then, on
    /// a match, do NOTHING — no add, no update — while the session opened with
    /// the new values anyway. Changing the name, the credential, the cipher or
    /// the device family and saving to the same group therefore looked like it
    /// worked, and was gone the moment the host was opened from the sidebar
    /// instead. The match also ignored the connection KIND — harmless only
    /// because the sheet's group picker is SSH-only today, which is exactly
    /// the kind of accident that stops being harmless quietly. `sameConnection`
    /// (Models) is the one definition of "same target" in this app — the same
    /// one recents dedup by — and it includes the kind.
    /// `makeCredential` (Add Host): creates the credential a typed password
    /// becomes — called only on the paths that really add or update.
    private func saveSession(host: Host, toGroupNamed groupName: String, addOnly: Bool = false,
                             makeCredential: (() -> UUID?)? = nil,
                             formSetsBadge: Bool = false, formSetsEnvironment: Bool = false,
                             onSaved: ((Host) -> Void)? = nil) {
        var host = host
        // Saving from Quick Connect is a user action, so it has to re-arm
        // writes the same way every HostStore mutator does — this path
        // reaches into `groups` directly and used to skip that, which
        // under post-corrupt suppression meant the new group appeared in
        // the sidebar and was never written to disk.
        // The host appended below carries NO label by construction — Quick
        // Connect builds it from an address and a credential.
        // Found, and named, through ONE decision (`HostStore
        // .quickConnectGroupName` / `quickConnectGroupIndex`): a raw lookup and
        // a raw append made a "Branch⟨U+2028⟩BKK" group that the next launch
        // cleaned to "Branch BKK" — and the same text then made a second one.
        guard let index = store.quickConnectGroupIndex(for: groupName) else {
            if let makeCredential { host.credentialID = makeCredential() }
            store.noteExplicitUserMutation()
            let roots = Set(GroupTree.children(of: nil, in: store.groups).map(\.id))
            store.groups.append(HostGroup(name: HostStore.quickConnectGroupName(groupName), hosts: [host]))
            // The new group goes in the workspace being shown.
            WorkspaceDefaults.adoptNewRoots(since: roots, groups: store.groups)
            store.save()
            onSaved?(host)
            return
        }
        guard let existing = store.groups[index].hosts.first(where: { $0.sameConnection(as: host) }) else {
            if let makeCredential { host.credentialID = makeCredential() }
            store.noteExplicitUserMutation()
            store.groups[index].hosts.append(host)
            store.save()
            onSaved?(host)
            return
        }
        // Same target, already saved. Keep the entry's own id — the sidebar
        // rows and everything else holding a host id are keyed on it, and a
        // fresh id would read as a delete plus an insert — and its SECTION,
        // which this form has never heard of: writing its nil over the
        // heading unfiled the host as a side effect of "Update Saved Host".
        var updated = host.carryingLocalFiling(from: existing)
        // The form's nil means no forwards were typed (they sit under its
        // Advanced row) — Update must not wipe the saved host's. Typed ones
        // replace them, and the change is listed in the dialog.
        if updated.forwards == nil { updated.forwards = existing.forwards }
        // The Session name field is optional and the form fills it with the
        // address (or the device leaf) when it is left empty. That is not a
        // name the user asked to save, so it neither counts as a change nor
        // renames a saved host: nobody ticks "save to group" expecting
        // “Core Switch” to become 10.0.0.1.
        if isGeneratedName(host) { updated.name = existing.name }
        // What the form could not say, the saved entry keeps (Fable round 3:
        // New SSH Tab + save turned a saved SRV / JMP into SSH, and a form
        // without the Environment row dropped a "prod" tag).
        if !formSetsBadge {
            updated.sshBadge = existing.sshBadge
            updated.isJumpServer = existing.isJumpServer
        }
        if !formSetsEnvironment { updated.environment = existing.environment }
        var changes = Self.savedHostChanges(from: existing, to: updated)
        if makeCredential != nil {
            changes.append(String(localized: "credential: \(existing.credentialID == nil ? String(localized: "none") : String(localized: "saved credential")) → new saved credential"))
        }
        // Nothing differs — the common "connect again to a host I already
        // saved" case. Silence is the right answer only HERE.
        guard !changes.isEmpty else {
            onSaved?(existing)
            // Add Host opens nothing, so silence would look like the click
            // did nothing at all.
            if addOnly {
                DispatchQueue.main.async {
                    let alert = SheepAlert()
                    alert.messageText = String(localized: "“\(Self.sanitizedForDialog(existing.name))” is already saved in “\(Self.sanitizedForDialog(groupName))”")
                    alert.informativeText = String(localized: "Nothing was added — the saved host already has these settings.")
                    alert.addButton(withTitle: String(localized: "OK"))
                    alert.sheepStyled().runModal()
                }
            }
            return
        }
        // Deferred a turn, for the reason SidebarView.reportNameTaken is:
        // this runs from the sheet's Connect button while the sheet is still
        // on screen, and an alert stacked on a sheet is a mess.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let alert = SheepAlert()
            alert.messageText = String(localized: "“\(Self.sanitizedForDialog(existing.name))” is already saved in “\(Self.sanitizedForDialog(groupName))”")
            alert.informativeText = (addOnly ? String(localized: "A saved host already points at this target, with different settings.")
                                             : String(localized: "This session connects to the same target with different settings."))
                + "\n\n" + changes.joined(separator: "\n") + "\n\n"
                + (addOnly ? String(localized: "Update rewrites the saved host with what you entered; Keep leaves it as it is and adds nothing.")
                           : String(localized: "Update rewrites the saved host; Keep leaves it alone. Either way this session opens with the settings you just entered."))
            alert.addButton(withTitle: String(localized: "Update Saved Host"))
            alert.addButton(withTitle: String(localized: "Keep Saved Host"))
            guard alert.sheepStyled().runModal() == .alertFirstButtonReturn else { return }
            var updated = updated
            if let makeCredential { updated.credentialID = makeCredential() }
            // updateHost finds the entry by id, carries matching recents over,
            // re-arms writes and saves.
            self.store.updateHost(updated)
            onSaved?(updated)
        }
    }

    /// True when this host's name is the one the form invents for an empty
    /// Session name field: the address for SSH, the device leaf for serial.
    private func isGeneratedName(_ host: Host) -> Bool {
        host.name == host.address || host.name == (host.address as NSString).lastPathComponent
    }

    /// What saving this session would change about the host already in the
    /// group, in words. Empty = the two say the same thing, so there is
    /// nothing to ask about. Compared as EFFECTIVE values (a nil cipher is
    /// auto, a nil agentForward is off, a nil vendor is auto) — an entry
    /// written before one of those fields existed must not read as a change
    /// for the rest of its life.
    private static func savedHostChanges(from existing: Host, to incoming: Host) -> [String] {
        var changes: [String] = []
        // Cleaned on both sides, for the same reason as `importDiffDescription`.
        if ConfigurationHygiene.cleanedName(incoming.name) != ConfigurationHygiene.cleanedName(existing.name) {
            changes.append(String(localized: "name: \(sanitizedForDialog(existing.name)) → \(sanitizedForDialog(incoming.name))"))
        }
        if incoming.credentialID != existing.credentialID {
            let label = { (id: UUID?) in id == nil ? String(localized: "none") : String(localized: "saved credential") }
            changes.append(String(localized: "credential: \(label(existing.credentialID)) → \(label(incoming.credentialID))"))
        }
        if (incoming.cipherMode ?? .auto) != (existing.cipherMode ?? .auto) {
            changes.append(String(localized: "cipher: \((existing.cipherMode ?? .auto).label) → \((incoming.cipherMode ?? .auto).label)"))
        }
        if (incoming.agentForward ?? false) != (existing.agentForward ?? false) {
            changes.append(String(localized: "agent forwarding: \(onOff(existing.agentForward ?? false)) → \(onOff(incoming.agentForward ?? false))"))
        }
        if incoming.highlightVendor != existing.highlightVendor {
            changes.append(String(localized: "device family: \(existing.highlightVendor.localizedLabel) → \(incoming.highlightVendor.localizedLabel)"))
        }
        if (incoming.disablePaging ?? false) != (existing.disablePaging ?? false) {
            changes.append(String(localized: "disable paging: \(onOff(existing.disablePaging ?? false)) → \(onOff(incoming.disablePaging ?? false))"))
        }
        if incoming.skipsLog != existing.skipsLog {
            changes.append(String(localized: "don't log this session: \(onOff(existing.skipsLog)) → \(onOff(incoming.skipsLog))"))
        }
        // 6.1's fields (Fable round 2: a new badge / login / tag read as
        // "nothing to add" and was dropped).
        if incoming.badge != existing.badge {
            changes.append(String(localized: "type: \(existing.badge) → \(incoming.badge)"))
        }
        if (incoming.authMethod ?? .automatic) != (existing.authMethod ?? .automatic) {
            changes.append(String(localized: "authentication: \((existing.authMethod ?? .automatic).label) → \((incoming.authMethod ?? .automatic).label)"))
        }
        if incoming.environment != existing.environment {
            let label = { (env: HostEnvironment?) in env?.label ?? String(localized: "none") }
            changes.append(String(localized: "environment: \(label(existing.environment)) → \(label(incoming.environment))"))
        }
        // The id and the typed spec are one answer ("which path"), described
        // as one line: the typed text is shown, a saved reference as "saved host".
        if incoming.jumpHostID != existing.jumpHostID || incoming.jumpSpecValue != existing.jumpSpecValue {
            let label = { (host: Host) -> String in
                if host.jumpHostID != nil { return String(localized: "saved host") }
                return host.jumpSpecValue.map { Self.sanitizedForDialog($0) } ?? String(localized: "none")
            }
            changes.append(String(localized: "jump host: \(label(existing)) → \(label(incoming))"))
        }
        // nil from the form = none typed: the saved host keeps its own (see saveSession).
        if let typed = incoming.forwards, typed != (existing.forwards ?? []) {
            func list(_ host: Host) -> String {
                let labels = host.forwardSpecs.map(\.label)
                return labels.isEmpty ? String(localized: "none") : labels.joined(separator: ", ")
            }
            changes.append(String(localized: "port forwards: \(list(existing)) → \(list(incoming))"))
        }
        return changes
    }

    func close(tab: SessionTab) {
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        // Its stopwatch goes with it (6.1 (9)).
        FloatingTools.shared.forget(tab.id)
        switch tab.content {
        case .local(let controller):
            controller.detach()
        case .ssh(let controller):
            controller.stop()
        case .serial(let controller):
            controller.stop()
        case .web(let controller):
            controller.close()
        case .files(let controller):
            controller.close()
        case .ping(let controller):
            controller.close()
        case .desktop(let controller):
            controller.close()
        }
        tabs.remove(at: index)
        // A reconnect keeps the pane: the successor takes the place.
        if case .replacing(let old) = pendingPlacement, old == tab.id { return }
        let next = book.remove(tab.id)
        if selectedID == tab.id {
            selectedID = next
            // No `focusActiveTerminal` here: a shell exiting while the sidebar
            // search field or a find bar has the keyboard must not hand the
            // rest of the typing to the next pane's device. The pane tree
            // focuses its pane with the NSTextView/NSOutlineView guard.
        }
    }

    /// Close every pane of a tab (the tab strip's ×, File → Close Tab).
    func close(workspace id: UUID) {
        for session in book.sessions(ofWorkspace: id) {
            if let tab = tab(id: session) { close(tab: tab) }
        }
    }

    func closeCurrentWorkspace() {
        if let ws = selectedWorkspace { close(workspace: ws.id) }
    }

    /// The user closing a whole tab (its ×, its context menu, File → Close
    /// Tab ⇧⌘W): a tab of several panes asks first, since every pane goes
    /// (`WorkspaceBook.panesToConfirm`); a lone pane closes as before.
    func requestClose(workspace id: UUID) {
        let closing = book.sessions(ofWorkspace: id).compactMap { tab(id: $0) }
        if let count = book.panesToConfirm(closingWorkspace: id), !confirmClosingPanes(count) { return }
        close(workspace: id)
    }

    func requestCloseCurrentWorkspace() {
        if let ws = selectedWorkspace { requestClose(workspace: ws.id) }
    }

    /// "Close N panes?" — Close Tab (red) / Cancel, Cancel the default for
    /// Return and Escape, as Quit with live sessions does. No caption. The
    /// button says "Close Tab", not "Close": SheepAlert reads a bare "Close"
    /// as the dismiss button (Escape would press it).
    private func confirmClosingPanes(_ count: Int) -> Bool {
        let alert = SheepAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Close \(count) panes?")
        let close = alert.addButton(withTitle: String(localized: "Close Tab"))
        let cancel = alert.addButton(withTitle: String(localized: "Cancel"))
        close.keyEquivalent = ""
        cancel.keyEquivalent = "\r"
        close.hasDestructiveAction = true
        return alert.sheepStyled().runModal() == .alertFirstButtonReturn
    }

    func select(workspace id: UUID) {
        guard let ws = book.workspace(id: id) else { return }
        chipSelection = []
        selectedID = ws.focused
        DispatchQueue.main.async { [weak self] in self?.focusActiveTerminal() }
    }

    /// The policy lives in `ReconnectBudget` (Models) so it can be tested
    /// without a window; this is only where it is consulted.
    private var reconnectBudget = ReconnectBudget()

    /// A session that had connected successfully and then dropped gets up to
    /// three automatic reconnect attempts (2 s / 5 s / 10 s backoff). Serial
    /// counts too — a console cable on a rebooting switch drops exactly the
    /// same way an SSH session does.
    private func scheduleAutoReconnect(for tab: SessionTab) {
        guard autoReconnect else { return }
        let host: Host
        switch tab.content {
        case .ssh(let controller): host = controller.host
        case .serial(let controller) where !controller.isShared: host = controller.host
        case .serial, .local, .web, .files, .ping, .desktop: return
        }
        let attempts = tab.autoReconnectAttempts
        guard attempts < 3 else {
            // Say so. Three silent failures and then nothing looks exactly
            // like a tab that is still trying, and the user waits for a
            // reconnect that is never coming.
            tab.statusInfo = "disconnected — auto-reconnect gave up"
            return
        }
        // Never loop on a session that failed its very first connect
        // (wrong password / unreachable) — only revive proven sessions.
        guard tab.wasConnected || attempts > 0 else { return }
        // Overall cap on top of the per-drop limit: at most 10 drops per host
        // per hour are recovered from automatically.
        guard reconnectBudget.claim(host: host, attempt: attempts) else {
            tab.statusInfo = "disconnected — auto-reconnect limit reached"
            return
        }

        let delay = [2.0, 5.0, 10.0][attempts]
        let tabID = tab.id
        tab.reconnectPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak tab] in
            tab?.reconnectPending = false
            // Re-check the setting, not just the tab: the user may have turned
            // auto-reconnect off during the 2/5/10 s wait, and a queued block
            // must not connect anyway.
            guard let self, self.autoReconnect,
                  let current = self.tabs.first(where: { $0.id == tabID }),
                  current.statusInfo == "disconnected" else { return }
            let focusBefore = self.selectedID
            // The successor itself, not "the tab now selected": a session
            // that dropped in a background tab or an unfocused pane put its
            // count on whatever the user was looking at, so it got one retry
            // instead of three and never said it gave up (review 2026-11-11).
            if let newTab = self.reconnect(tab: current) {
                newTab.autoReconnectAttempts = attempts + 1
                newTab.wasConnected = true
                // Don't steal focus if the user was working in another tab.
                if focusBefore != tabID {
                    self.selectedID = focusBefore
                }
            }
        }
    }

    /// Where a reconnected tab's old id leads (Broadcast's ticks follow it).
    private(set) var sessionMoves = AISessionMoves()

    /// What the tab that takes another's place gets of it: the stopwatch, the AI conversation, the device family and the highlight switch.
    @MainActor private struct CarriedOver {
        private let id: UUID, vendor: Vendor, manual: Bool, highlight: Bool, tools: FloatingTools.Carried, typing: ConnectionCardPlan.Rest?
        var isAutoDetected: Bool { !manual && vendor != .auto }

        init(_ old: SessionTab) {
            id = old.id; vendor = old.highlightVendor; manual = old.vendorManuallyChosen; highlight = old.highlightEnabled
            tools = FloatingTools.shared.take(old.id)
            typing = AppModel.shared.terminalHost(ofSession: old.id)?.stillTyped
        }

        func give(to newTab: SessionTab) {
            FloatingTools.shared.give(tools, to: newTab.id)
            if let typing { AppModel.shared.terminalHost(ofSession: newTab.id)?.inherit(typing) }
            AIPanelModel.shared.carry(from: id, to: newTab.id)
            newTab.vendorManuallyChosen = manual
            // An explicit choice (including an explicit .auto) must keep
            // passive detection OFF on the new controller too.
            if manual {
                switch newTab.content {
                case .ssh(let controller): controller.suppressVendorDetection()
                case .serial(let controller): controller.suppressVendorDetection()
                case .local, .web, .files, .ping, .desktop: break
                }
            }
            // didSet on these re-applies the family (adoptVendor → repaint if
            // enabled) and the on/off state; once the session connects, the
            // onStatus/onData path schedules the first paint.
            newTab.highlightVendor = vendor
            if isAutoDetected {
                switch newTab.content {
                case .ssh(let controller): controller.carryAutoDetected(vendor)
                case .serial(let controller): controller.carryAutoDetected(vendor)
                case .local, .web, .files, .ping, .desktop: break
                }
            }
            // Carrying the toggle over is not the user toggling: the didSet
            // writes `highlightDefault` for the NEXT tab, and an automatic
            // reconnect of a tab the user had switched off was silently
            // changing the default for every tab after it. Put it back.
            let defaultBefore = UserDefaults.standard.object(forKey: "highlightDefault")
            newTab.highlightEnabled = highlight
            UserDefaults.standard.set(defaultBefore, forKey: "highlightDefault")
        }
    }

    /// Tears down an SSH/serial tab and opens a fresh session to the same
    /// host, keeping the tab's position in the strip. Returns the successor
    /// tab — nil when none was opened (a web / Files / Ping tab restarts in
    /// place, a stale caller, an open that was refused).
    @discardableResult
    func reconnect(tab: SessionTab, askPasswordFor refused: RefusedLogin? = nil) -> SessionTab? {
        // A stale caller — a context menu left open across an automatic
        // reconnect — must not open a SECOND session to the host and take
        // the log file out from under the one already running.
        guard tabs.contains(where: { $0.id == tab.id }) else { return nil }
        var host: Host
        var refusedPasswords = RefusedPasswords()
        var serialLog: Bool?
        var handedLogger: SessionLogger?
        // The tab keeps the name its device's prompt gave it (PromptName).
        let carriedPromptName = tab.promptName
        // A speed picked while the console was down moves its Recent row on reconnect (5.0 (40)).
        let carriedNotedBaud = tab.notedSerialBaud
        switch tab.content {
        case .ssh(let controller):
            host = controller.hostToKeep
            refusedPasswords = controller.refusedPasswords
            // Keep the same log file across the reconnect — a fresh file
            // per attempt scatters one session over N logs.
            handedLogger = controller.handOverLogger()
        case .serial(let controller):
            host = controller.host
            // Carry the per-session logging choice into the new session.
            serialLog = controller.logOverride
            handedLogger = controller.handOverLogger()
        case .web(let controller):
            // "Reconnect" on a web tab is a reload: same page, same session.
            controller.reload()
            return nil
        case .files(let controller):
            controller.card.claimsKeyboard = controller.phase == .connected && selectedID == tab.id
            controller.connectAgain()
            return nil
        case .ping(let controller):
            controller.restartAll()
            return nil
        case .desktop(let controller):
            tab.awaitsConnect = false
            controller.connectAgain()
            return nil
        case .local: return nil
        }
        // The successor tab is rebuilt from scratch, so its highlight state
        // would revert to defaults — throwing away a device family the user
        // picked (or that was auto-detected) mid-session, and the on/off
        // toggle. Carry all three across. (A tab left on .auto with no manual
        // choice will simply re-detect on the reconnected stream anyway.)
        // The stopwatch survives the reconnect — a reboot is what it times (Fable).
        let kept = CarriedOver(tab)
        // A family the FINGERPRINT chose is written onto `controller.host` by
        // `adoptVendor`, so `open` would read it as a saved choice and switch
        // detection off for good on the successor — while the tab flag said
        // it was nobody's choice. Open with `.auto`, then hand the family and
        // the provisional lock to the new controller below.
        if kept.isAutoDetected { host.vendor = .auto }
        let index = tabs.firstIndex { $0.id == tab.id }
        let tabsBefore = tabs.count
        // The successor takes this pane's place (`attach` reads it).
        pendingPlacement = .replacing(tab.id)
        close(tab: tab)
        // `.complete`: the controller's host is the one this session actually
        // connected with, completed once already if it was ever a target.
        // Running the lookup again against today's store is how a session
        // that said "Enter manually" drifted onto a saved credential on its
        // reconnect (recheck finding 3); the password it authenticated with is
        // in `passwordCache`, keyed on this very host.
        open(host: host, completeness: .complete, serialLog: serialLog, reusingLogger: handedLogger,
             promptName: carriedPromptName, askPasswordFor: refused, refusedPasswords: refusedPasswords)
        // `attach` consumed the placement; if nothing was opened, the old
        // pane must not linger in the book.
        if case .replacing(let old) = pendingPlacement {
            pendingPlacement = .newTab
            let next = book.remove(old)
            if selectedID == old { selectedID = next }
        }
        // Only a successor that was really opened (close took one, open added
        // one) — never another tab: when the open was refused, the last tab
        // is somebody else's and must not take this one's family or count.
        guard tabs.count == tabsBefore, let newTab = tabs.last else { return nil }
        do {
            sessionMoves.move(from: tab.id, to: newTab.id)
            sessionMoves.prune(keeping: Set(tabs.map(\.id)))
            newTab.notedSerialBaud = carriedNotedBaud
            kept.give(to: newTab)
            if let index, tabs.count > 1, index < tabs.count - 1 {
                tabs.removeLast()
                tabs.insert(newTab, at: index)
            }
        }
        return newTab
    }

    func closeCurrentTab() {
        if let tab = selectedTab {
            close(tab: tab)
        }
        // Closing the last TAB does not close the window. It used to, back
        // when a closed window merely left the app running invisibly; now that
        // the window is the app's life, that made ⇧⌘W on a single tab quit
        // SheepTerm outright. The window has a designed empty state
        // (`EmptyPaneView`) — landing on it is the honest result of closing
        // the last tab, and ⌘Q or the close button are still how you quit.
    }

    func selectTab(number: Int) {
        if let session = book.focusedSession(ofWorkspaceNumber: number) {
            selectedID = session
            DispatchQueue.main.async { [weak self] in self?.focusActiveTerminal() }
        }
    }

    /// Drag-and-drop in the tab strip: `gap` is counted before the tab is
    /// removed (see `TabOrder`). Selection follows the tab id, so it never
    /// changes here.
    /// Tab strip drag: `id` is a WORKSPACE id.
    func moveTab(id: UUID, toGap gap: Int) {
        book.move(workspace: id, toGap: gap)
    }

    /// Tabs → Move Tab Left/Right (⌃⌘← / ⌃⌘→) on the visible tab.
    func moveSelectedTab(right: Bool) {
        guard let ws = selectedWorkspace, let from = book.workspaces.firstIndex(where: { $0.id == ws.id }),
              let gap = TabOrder.gap(movingOneStep: from, right: right, count: book.workspaces.count) else { return }
        moveTab(id: ws.id, toGap: gap)
    }

    func selectAdjacentTab(offset: Int) {
        guard let current = selectedID ?? tabs.first?.id,
              let next = book.focusedSession(ofWorkspaceAdjacentTo: current, offset: offset) else { return }
        selectedID = next
        DispatchQueue.main.async { [weak self] in self?.focusActiveTerminal() }
    }

    // MARK: - Split panes (4.2 (7))

    /// A click (or Tab-focus) landed in a pane's terminal: that session is
    /// the one the menus and the status bar talk about now.
    func noteFocus(view: TerminalView) {
        guard let tab = tabs.first(where: { terminalHost(of: $0)?.terminalView === view }) else { return }
        if selectedID != tab.id { selectedID = tab.id }
    }

    /// ⌘D / ⌘⇧D: a second session on the focused pane's host, beside it.
    /// A serial console cannot be opened twice (the port is exclusive).
    #if DEBUG
    /// Screenshots: a demo Ping tab split beside the focused pane.
    func debugPingDemoBeside() {
        guard let tab = selectedTab else { return }
        // SHEEPTERM_DEBUG_PING_PROMO_DOWN=1: below (full width, graph shown).
        let down = ProcessInfo.processInfo.environment["SHEEPTERM_DEBUG_PING_PROMO_DOWN"] == "1"
        pendingPlacement = .split(beside: tab.id, down ? .down : .right)
        openPing(inNewTab: true)
        pendingPlacement = .newTab
        if case .ping(let ping)? = selectedTab?.content {
            ping.loadDemo()
            if let first = ping.rows.first { ping.selection = [first.id] }
        }
    }
    #endif

    /// Split Right / Down are greyed when the split would be refused (a
    /// full tab, off the 3 × 3 grid — `PaneLayout.isGrid`, 6.0 (12) — or a
    /// Ping pane that would lose its half) — the menu said yes and then
    /// beeped (review 6.0 (2)).
    func canSplitFocusedPane(_ direction: PaneDirection) -> Bool {
        guard let tab = selectedTab, let ws = selectedWorkspace, ws.paneCount < PaneLayout.maxPanes else { return false }
        var isPing = false
        switch tab.content {
        case .ping: isPing = true
        // What `splitFocusedPane` can only beep at: a cable is exclusive
        // (a telnet console opens again), a Files tab has no second copy.
        case .serial(let controller): guard controller.isTelnet, !controller.isShared else { return false }
        case .files, .desktop: return false
        case .local, .ssh, .web: break
        }
        return book.canSplit(beside: tab.id, direction, compact: isPing)
    }

    func splitFocusedPane(_ direction: PaneDirection) {
        guard let tab = selectedTab, canSplitFocusedPane(direction) else { NSSound.beep(); return }
        pendingPlacement = .split(beside: tab.id, direction)
        switch tab.content {
        case .local:
            newLocalTab()
        case .ssh(let controller):
            // Same as `reconnect`: a family the FINGERPRINT chose is written
            // onto `controller.host`; opening with it would read as a saved
            // choice and switch detection off on the new pane for good.
            var host = controller.hostToKeep.forSecondSession
            if !tab.vendorManuallyChosen && tab.highlightVendor != .auto { host.vendor = .auto }
            open(host: host, completeness: .complete, refusedPasswords: controller.refusedPasswords)
        case .serial(let controller):
            // A cable is exclusive; a telnet console opens again like SSH.
            guard controller.isTelnet, !controller.isShared else { NSSound.beep(); break }
            var host = controller.host
            if !tab.vendorManuallyChosen && tab.highlightVendor != .auto { host.vendor = .auto }
            open(host: host, completeness: .complete)
        case .web(let controller):
            // The same site beside it, on the page the tab is on now.
            var host = controller.host
            if let url = controller.webView.url?.absoluteString, WebAddress.sameOrigin(url, host.address) {
                host.address = url
            }
            open(host: host, completeness: .complete)
        case .files, .desktop:
            NSSound.beep()
        case .ping:
            openPing(inNewTab: true)
        }
        pendingPlacement = .newTab
    }

    /// Tab menu → Duplicate (5.0 (22)): a second session to an SSH tab's
    /// host, in its own tab right after it. Same rules as ⌘D: the session's
    /// own host (`.complete` — the password it logged in with is in
    /// `passwordCache`, a typed one is asked again), a fingerprinted family
    /// opened as `.auto`. Serial cannot (the port is exclusive).
    func duplicate(tab: SessionTab) {
        guard tabs.contains(where: { $0.id == tab.id }), case .ssh(let controller) = tab.content else {
            NSSound.beep()
            return
        }
        var host = controller.hostToKeep.forSecondSession
        if !tab.vendorManuallyChosen && tab.highlightVendor != .auto { host.vendor = .auto }
        pendingPlacement = .tabAfter(tab.id)
        open(host: host, completeness: .complete, refusedPasswords: controller.refusedPasswords)
        pendingPlacement = .newTab
    }

    /// Tab menu / Edit → Copy All Output (5.0 (22)): everything the tab's
    /// terminal still holds — scrollback and screen, the normal screen even
    /// while vim or less is up — as plain text (`OutputExport`).
    func copyAllOutput(tab: SessionTab? = nil) {
        guard let tab = tab ?? selectedTab, let host = terminalHost(of: tab) else { NSSound.beep(); return }
        let text = OutputExport.text(rows: OutputExport.rows(of: host.terminalView.terminal.primary))
        guard !text.isEmpty else { NSSound.beep(); return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// Whether Copy All Output has a terminal to read.
    var canCopyAllOutput: Bool {
        selectedTab.flatMap { terminalHost(of: $0) } != nil
    }

    /// Sidebar → Open in Split: `host` to the right of the focused pane (or
    /// its own tab when there is none).
    /// Right-click a host ▸ Open in Split ▸ a side (6.0 (56), the user:
    /// "people don't know they can drag to split"). No room on that side =
    /// its own tab, as before.
    func openInSplit(host: Host, side: PaneDirection = .right) {
        if let focused = selectedID, book.canSplit(beside: focused, side) {
            pendingPlacement = .split(beside: focused, side)
        }
        open(host: host)
        pendingPlacement = .newTab
    }

    /// Whether Open in Split ▸ `side` has room beside the focused pane.
    func canOpenInSplit(_ side: PaneDirection) -> Bool {
        guard let focused = selectedID, (selectedWorkspace?.paneCount ?? 1) < PaneLayout.maxPanes else { return false }
        return book.canSplit(beside: focused, side)
    }

    /// Tab right-click ▸ Split with ▸ another tab: every pane of that tab
    /// joins this one on the right — the menu twin of dropping its chip.
    func splitCandidates(for session: UUID) -> [(id: UUID, title: String)] {
        splitChoices(for: session).filter(\.possible).map { ($0.id, $0.title) }
    }

    /// Every other tab, and whether it can share one with this (6.1 (5), the
    /// owner: a tab menu with no Split with at all read as missing — one that
    /// cannot is shown greyed). Either way round: that tab into this one, or
    /// this one into that (a Ping tab keeps half of its tab, so it often only
    /// fits the second way).
    func splitChoices(for session: UUID) -> [(id: UUID, title: String, possible: Bool)] {
        guard let here = book.workspace(containing: session) else { return [] }
        return book.workspaces.filter { $0.id != here.id }.compactMap { ws in
            guard let tab = tab(id: ws.focused) else { return nil }
            let possible = book.accepts(.workspace(ws.id), beside: here.focused, .right)
                || book.accepts(.workspace(here.id), beside: ws.focused, .right)
            return (ws.id, tab.title, possible)
        }
    }

    func splitWith(workspace other: UUID, into session: UUID) {
        guard let here = book.workspace(containing: session), let there = book.workspace(id: other) else { NSSound.beep(); return }
        if book.accepts(.workspace(other), beside: here.focused, .right) {
            mergeWorkspace(other, beside: here.focused, .right)
        } else {
            // This tab into that one instead (a Ping tab beside a terminal).
            mergeWorkspace(here.id, beside: there.focused, .right)
        }
    }

    // MARK: - Several at once (6.1 (3), the owner: "split หลายๆ อันได้ทำยังไงให้ง่าย")

    /// Chips ⌘-clicked into the selection, beside the selected tab (whose
    /// chip is always part of it). A plain click clears it.
    @Published var chipSelection: Set<UUID> = []

    /// ⌘-click on a chip: in or out of the selection; the selected tab joins it.
    func toggleChipSelection(_ workspace: UUID) {
        if let here = selectedWorkspace?.id, here != workspace { chipSelection.insert(here) }
        if chipSelection.contains(workspace) { chipSelection.remove(workspace) } else { chipSelection.insert(workspace) }
    }

    /// The selected chips that still exist, in strip order.
    var selectedChips: [UUID] {
        book.workspaces.map(\.id).filter(chipSelection.contains)
    }

    /// The panes of `ids`, in strip order — what Split Together gathers.
    private func sessions(ofWorkspaces ids: [UUID]) -> [UUID] {
        let wanted = Set(ids)
        return book.workspaces.filter { wanted.contains($0.id) }.flatMap(\.sessions)
    }

    /// Whether gathering `ids` would change anything (two panes at least that can share a grid).
    func canSplitTogether(_ ids: [UUID]) -> Bool {
        var trial = book
        return trial.gather(sessions(ofWorkspaces: ids)) != nil
    }

    /// Tab right-click ▸ Split Together (the ⌘-clicked chips) / Split with ▸
    /// All Tabs: every pane of those tabs in one tab, as a grid
    /// (`WorkspaceBook.gather`); past nine they stay in their tabs.
    func splitTogether(_ ids: [UUID], focus: UUID? = nil) {
        guard let ws = book.gather(sessions(ofWorkspaces: ids), focus: focus) else { NSSound.beep(); return }
        chipSelection = []
        focusMoved(ws.focused)
    }

    /// Sidebar ▸ Open in Split on several hosts, or a group ▸ Open All in
    /// Split: each opens as usual, then the new sessions gather into one tab
    /// (the first nine; the rest keep their own tabs).
    func openInSplit(hosts: [Host]) {
        // A saved split keeps its own tab and layout: gathered with the
        // rest it was flattened into the common grid (6.1 (52)).
        let splits = hosts.filter { $0.kind == .split }
        let before = Set(tabs.map(\.id))
        for host in hosts where host.kind != .split { open(host: host) }
        let opened = tabs.map(\.id).filter { !before.contains($0) }
        if let ws = book.gather(opened) { focusMoved(ws.focused) }
        for host in splits { open(host: host) }
        collapseSidebar()
    }

    /// Sidebar ▸ Connect on several hosts: each in its own tab.
    func connect(hosts: [Host]) {
        for host in hosts { open(host: host) }
        collapseSidebar()
    }

    /// ⌥⌘ arrows: the keyboard to the neighbouring pane.
    func focusPane(_ direction: PaneDirection) {
        guard let focused = selectedID, let ws = selectedWorkspace,
              let next = ws.layout.neighbor(of: focused, direction) else { NSSound.beep(); return }
        selectedID = next
        DispatchQueue.main.async { [weak self] in self?.focusActiveTerminal() }
    }

    /// ⇧⌘↵: the focused pane alone, and back.
    func toggleZoomFocusedPane() {
        guard let focused = selectedID else { return }
        book.toggleZoom(focused)
    }

    func evenOutPanes(workspace id: UUID) { book.equalize(workspace: id) }
    func evenOutCurrentPanes() { if let ws = selectedWorkspace { evenOutPanes(workspace: ws.id) } }

    func moveDivider(workspace id: UUID, split: UUID, index: Int, to position: CGFloat) {
        book.moveDivider(workspace: id, split: split, index: index, to: position)
    }

    // MARK: - Pane drag and drop (pane headers, tab chips, sidebar hosts)

    /// A tab chip being dragged below the strip, over the panes: the strip
    /// hands the pointer to `activePaneTree` (the selected tab's tree, which
    /// registers itself), the tree draws the zone and writes it back to
    /// `chipDropZone`, the strip reads that on release. Neither is published:
    /// a `@Published` point re-rendered every menu, the sidebar and the
    /// status bar on each mouse move (review finding).
    weak var activePaneTree: PaneTreeView?
    var chipDropZone: (pane: UUID, direction: PaneDirection)?

    /// After a successful drag: the moved session has the keyboard.
    private func focusMoved(_ session: UUID) {
        selectedID = session
        DispatchQueue.main.async { [weak self] in self?.focusActiveTerminal() }
    }

    /// A pane header dropped on another pane's edge.
    func movePane(_ session: UUID, beside target: UUID, _ direction: PaneDirection) {
        guard book.move(session: session, beside: target, direction) else { NSSound.beep(); return }
        focusMoved(session)
    }

    /// A tab chip dropped on a pane's edge: every pane of that tab joins this one.
    func mergeWorkspace(_ id: UUID, beside target: UUID, _ direction: PaneDirection) {
        guard book.merge(workspace: id, beside: target, direction),
              let focused = book.workspace(containing: target)?.focused else { NSSound.beep(); return }
        focusMoved(focused)
    }

    /// A pane header dropped on a tab chip.
    func movePane(_ session: UUID, toWorkspace id: UUID) {
        guard book.move(session: session, toWorkspace: id) else { NSSound.beep(); return }
        focusMoved(session)
    }

    /// A pane header dropped on the empty strip, Tabs → Unsplit, or Unsplit on a pane header's right-click menu.
    func movePaneToNewTab(_ session: UUID) {
        guard book.detach(session: session) != nil else { NSSound.beep(); return }
        focusMoved(session)
    }

    /// A pane header dropped between two tab chips or past the last: its own
    /// tab in that gap (the order before the move).
    func movePaneToNewTab(_ session: UUID, toGap gap: Int) {
        guard book.detach(session: session, toGap: gap) != nil else { NSSound.beep(); return }
        focusMoved(session)
    }

    func moveFocusedPaneToNewTab() {
        guard let focused = selectedID else { NSSound.beep(); return }
        movePaneToNewTab(focused)
    }

    /// A sidebar host dropped on a pane's edge: a new session there.
    func dropHost(_ host: Host, beside target: UUID, _ direction: PaneDirection) {
        guard book.canSplit(beside: target, direction) else {
            NSSound.beep(); return
        }
        pendingPlacement = .split(beside: target, direction)
        open(host: host)
        pendingPlacement = .newTab
    }

    /// The saved host behind a `host:<uuid>` drag from the sidebar.
    func savedHost(id: UUID) -> Host? {
        store.groups.lazy.flatMap(\.hosts).first { $0.id == id }
    }

    /// ⌘⇧H — flips display highlighting for the active SSH/serial session.
    /// Switches the visible tab's highlight pack.
    ///
    /// The choice is remembered on the host too, so the next connect starts
    /// there — a serial console you had to identify by eye should only need
    /// identifying once. Everything already on screen is RE-coloured, which
    /// is the whole reason highlighting moved into the grid; on a full
    /// scrollback that repaint costs ~200 ms of main thread.
    func setHighlightVendorCurrent(_ vendor: Vendor) {
        guard let tab = selectedTab else { return }
        // A local shell has no vendor: nothing below applies to it, and
        // recording a manual choice and a highlightVendor for it only left
        // state that reads as if something had happened. The menu disables the
        // item too; this is the half that cannot be reached around.
        if case .local = tab.content { return }
        if case .web = tab.content { return }
        // Mark the choice as the user's BEFORE changing the vendor, and stop
        // passive detection on the controller — a deliberate pick (including
        // an explicit Auto) must never be undone by the stream fingerprint.
        tab.vendorManuallyChosen = true
        switch tab.content {
        case .ssh(let controller):
            controller.suppressVendorDetection()
            store.setVendor(vendor, matching: controller.host)
        case .serial(let controller):
            controller.suppressVendorDetection()
            store.setVendor(vendor, matching: controller.host)
        case .local, .web, .files, .ping, .desktop: break
        }
        tab.highlightVendor = vendor
    }

    /// The File Server popover's family pick for a tab it could not detect:
    /// this tab only (highlight follows); the saved host is NOT changed —
    /// the status bar and the View menu are where a family gets saved.
    func setHighlightVendorForTabOnly(_ vendor: Vendor, tabID: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabID }) else { return }
        switch tab.content {
        case .ssh(let controller): controller.suppressVendorDetection()
        case .serial(let controller): controller.suppressVendorDetection()
        case .local, .web, .files, .ping, .desktop: return
        }
        tab.vendorManuallyChosen = true
        tab.highlightVendor = vendor
    }

    /// The device address a tab talks to, for File Server's route lookup.
    /// Nil for serial, local and web tabs (the popover then shows the Mac's
    /// primary address).
    func deviceAddress(of tab: SessionTab) -> String? {
        switch tab.content {
        case .ssh(let controller): return controller.host.address
        case .serial(let controller) where controller.isTelnet && !controller.isShared: return controller.host.address
        default: return nil
        }
    }

    func toggleHighlightCurrent() {
        guard let tab = selectedTab else { return }
        switch tab.content {
        case .ssh, .serial:
            tab.highlightEnabled.toggle() // didSet records the new default
        case .local, .web, .files, .ping, .desktop:
            break
        }
    }

    /// The sidebar AND the AI panel slide in and out (0.15 s, the user) instead of appearing at once:
    /// done in one frame, the page under a web tab jumped 260 pt sideways
    /// while WebKit repainted a frame late — the right edge visibly kicked
    /// (the user, 2026-10-16). A terminal sends its new size only once the
    /// slide has settled (`ResizeCoalescer`), never per frame.
    static let sidebarAnimation = Animation.easeInOut(duration: 0.15)

    func toggleSidebar() {
        // Not away while one of its own sheets is up: they (Edit Host, Rename
        // Group, …) live in its view tree and went with it (`SheetGate`).
        if sidebarShown, !sidebarMayHide {
            NSSound.beep()
            return
        }
        withAnimation(Self.sidebarAnimation) { sidebarShown.toggle() }
        // Closing the sidebar must hand keyboard focus back to the
        // terminal — a sidebar-less window with focus stranded on the
        // (now hidden) List leaves the input-source HUD with no caret.
        if !sidebarShown {
            DispatchQueue.main.async { [weak self] in self?.focusActiveTerminal() }
        }
    }

    @Published var showQuickSearch = false

    // MARK: - USB serial console card (5.0 (29) shadow tab → 6.0 (14) card)

    /// A cable just plugged in: the "Console cable" card at the bottom right
    /// of the window. Every change goes through `SerialArrivalCard.reduce`
    /// (pure, harness-tested); this side only feeds events and runs effects.
    @Published private(set) var serialCard = SerialArrivalCard.State()
    private let serialWatcher = SerialWatcher()
    private var serialQuietUntil = Date.distantPast
    /// ONE timer, for the card's current deadline; replaced on every change.
    private var serialCardTimer: DispatchWorkItem?

    private func startSerialWatch() {
        serialWatcher.onArrived = { [weak self] path in
            // A port re-enumerating on wake is not a cable just plugged in.
            guard let self, Date() >= self.serialQuietUntil else { return }
            self.serialArrived(path)
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.serialQuietUntil = Date().addingTimeInterval(SerialArrival.wakeQuiet) }
        }
        serialWatcher.onGone = { [weak self] path in self?.serialCardEvent(.gone(path: path)) }
        let center = NotificationCenter.default
        // The card's window closing takes the card with it.
        center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] note in
            // Posted on main (queue: .main); the object only crosses into the main-actor closure.
            nonisolated(unsafe) let object = note.object
            MainActor.assumeIsolated {
                guard let window = object as? NSWindow else { return }
                _ = self?.serialCardEvent(.windowClosed(window.windowNumber))
            }
        }
        // Hidden app: nobody sees the card, its time stands still.
        center.addObserver(forName: NSApplication.didHideNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.serialCardEvent(.pause(.hidden)) }
        }
        center.addObserver(forName: NSApplication.didUnhideNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.serialCardEvent(.resume(.hidden)) }
        }
        // The card's window in the Dock: the same (Windows: a minimised window is its hidden app).
        for (name, event) in [(NSWindow.didMiniaturizeNotification, SerialArrivalCard.Event.pause(.hidden)),
                              (NSWindow.didDeminiaturizeNotification, SerialArrivalCard.Event.resume(.hidden))] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                nonisolated(unsafe) let object = note.object
                MainActor.assumeIsolated {
                    guard let self, let window = object as? NSWindow, self.serialCard.card?.window == window.windowNumber else { return }
                    _ = self.serialCardEvent(event)
                }
            }
        }
        // A menu open (the card's speed menu — or any menu while it is up):
        // the time stands still until it closes.
        center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.serialCardEvent(.pause(.menu)) }
        }
        center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.serialCardEvent(.resume(.menu)) }
        }
        serialWatcher.start()
        #if DEBUG
        // Screenshot runs only: SHEEPTERM_DEBUG_SERIAL_ARRIVE=/dev/cu.x plays a cable plugged in after 2 s.
        if let path = ProcessInfo.processInfo.environment["SHEEPTERM_DEBUG_SERIAL_ARRIVE"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.serialArrived(path) }
        }
        // SHEEPTERM_DEBUG_SERIAL_OPEN=<path> opens that console after 2 s, as the card would (a pty for the baud menu shots).
        if let path = ProcessInfo.processInfo.environment["SHEEPTERM_DEBUG_SERIAL_OPEN"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                self?.open(host: SerialArrival.host(for: path, saved: [], usb: SerialWatcher.usbDevice(at: path)))
            }
            // ...and SHEEPTERM_DEBUG_SERIAL_BAUD=<n> picks that speed from the status bar menu 2 s later.
            if let baud = ProcessInfo.processInfo.environment["SHEEPTERM_DEBUG_SERIAL_BAUD"].flatMap(Int.init) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                    if let tab = self?.selectedTab { self?.setBaud(baud, for: tab) }
                }
            }
        }
        #endif
    }

    private var openSerialPaths: Set<String> {
        Set(tabs.compactMap { tab -> String? in
            if case .serial(let controller) = tab.content, !controller.isTelnet { return controller.host.address }
            return nil
        })
    }

    /// The front main terminal window (the key one, else the frontmost
    /// visible one): where a new card goes. nil = none on screen.
    private var frontMainWindowNumber: Int? {
        let windows = NSApp.orderedWindows.filter { isMainTerminalWindow($0) && $0.isVisible && !$0.isMiniaturized }
        return (windows.first { $0.isKeyWindow } ?? windows.first)?.windowNumber
    }

    /// A cable plugged in: its default speed is today's rule (the saved
    /// serial host on that device, else `ConsoleBaud.baud(for:)`).
    private func serialArrived(_ path: String) {
        // Features ▸ Serial Console & Cable Card off: no card pops up.
        guard OptimizationPlan.Feature.isOn(.serial) else { return }
        let usb = SerialWatcher.usbDevice(at: path)
        let baud = SerialArrival.host(for: path, saved: store.groups.flatMap(\.hosts), usb: usb).port
        serialCardEvent(.arrived(path: path, detail: SerialArrivalCard.detail(path: path, usb: usb), baud: baud,
                                 window: frontMainWindowNumber, openPaths: openSerialPaths))
    }

    /// The one way the card changes. Returns the effect for Connect.
    @discardableResult
    func serialCardEvent(_ event: SerialArrivalCard.Event) -> SerialArrivalCard.Effect {
        var next = serialCard
        let effect = SerialArrivalCard.reduce(&next, event, now: Date())
        if next != serialCard {
            // Fade only when a card comes or goes, or a row does.
            if next.card?.generation != serialCard.card?.generation || next.card?.rows.count != serialCard.card?.rows.count {
                withAnimation(.easeOut(duration: 0.2)) { serialCard = next }
            } else {
                serialCard = next
            }
        }
        scheduleSerialCardTimer()
        return effect
    }

    private func scheduleSerialCardTimer() {
        serialCardTimer?.cancel()
        serialCardTimer = nil
        guard let deadline = serialCard.card?.deadline else { return }
        let item = DispatchWorkItem { [weak self] in self?.serialCardEvent(.tick) }
        serialCardTimer = item
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline.timeIntervalSinceNow) + 0.05, execute: item)
    }

    /// A row's Connect: that console at the row's speed — a speed picked on
    /// the card opens a copy, the saved host is never changed — or, when a
    /// tab already holds the port, that tab.
    func connectSerialCard(path: String) {
        switch serialCardEvent(.connect(path: path, openPaths: openSerialPaths)) {
        case .none, .openAll:
            return
        case .select(let path):
            let port = SerialArrival.calloutPath(path)
            if let tab = tabs.first(where: {
                if case .serial(let controller) = $0.content { return SerialArrival.calloutPath(controller.host.address) == port }
                return false
            }) {
                // That pane itself, not its workspace's last focus: in a split the
                // keyboard must land on the console (selecting it also un-zooms).
                selectedID = tab.id
                DispatchQueue.main.async { [weak self] in self?.focusActiveTerminal() }
            }
        case .open(let opening):
            open(host: serialCardHost(opening))
        }
        collapseSidebar()
    }

    /// Connect All / Open All in Split (6.1 (3)): every row's console at its
    /// speed, each in its own tab or all in one tab as a grid.
    func connectAllSerialCards(split: Bool) {
        guard case .openAll(let openings, let split) = serialCardEvent(.connectAll(split: split, openPaths: openSerialPaths)) else { return }
        let before = Set(tabs.map(\.id))
        for opening in openings { open(host: serialCardHost(opening)) }
        if split, let ws = book.gather(tabs.map(\.id).filter { !before.contains($0) }) { focusMoved(ws.focused) }
        collapseSidebar()
    }

    /// The host a card row opens: the saved one on that device (or a new
    /// one), a COPY at the row's speed.
    private func serialCardHost(_ opening: SerialArrivalCard.Opening) -> Host {
        var host = SerialArrival.host(for: opening.path, saved: store.groups.flatMap(\.hosts), usb: SerialWatcher.usbDevice(at: opening.path))
        host.port = opening.baud
        return host
    }

    /// Sidebar auto-collapses once a session is opened from it,
    /// giving the terminal the full window (expand again with ⌘0) — unless
    /// Keep Sidebar Open is on (`SidebarKeepOpen`). Every opening path comes
    /// through here; the terminal takes the keyboard either way.
    func collapseSidebar() {
        // A session opened while one of the sidebar's own sheets is up (a link
        // from another app) leaves the sidebar where it is: the sheet would go
        // with it (`SheetGate`). Any other sheet — Quick Connect closing on
        // Connect — does not hold it.
        if SidebarKeepOpen.closesOnOpen(stored: UserDefaults.standard.object(forKey: SidebarKeepOpen.key)),
           sidebarMayHide {
            withAnimation(Self.sidebarAnimation) { sidebarShown = false }
        }
        DispatchQueue.main.async { [weak self] in self?.focusActiveTerminal() }
    }

    private func installKeyMonitor() {
        // ⌘W closes the tab (not the window) and ⌘T always opens a local shell,
        // matching Terminal.app; the menu items keep the shortcuts discoverable.
        //
        // ⇧⌘H is here for a different reason: the application menu's Hide
        // (⌘H) wins the key-equivalent match against View → Toggle
        // Highlighting, so pressing ⇧⌘H HID THE APP instead of flipping the
        // colors. A local monitor sees the event before menu dispatch, which
        // is the only way to keep the documented shortcut.
        // The token is dropped on purpose: the monitor lives for the whole run
        // of the app and is never removed.
        _ = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Caps Lock (and the keypad/function bits) are in
            // `deviceIndependentFlagsMask` and are not part of the chord:
            // with Caps Lock on, `flags == .command` was false, the event
            // went to menu dispatch, and ⌘W became File → Close (the window)
            // while ⇧⌘H became Hide — the two mistakes this monitor exists
            // to prevent.
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                .subtracting([.capsLock, .numericPad, .function])
            guard flags == .command || flags == [.command, .shift] else { return event }
            // On non-Latin layouts (Thai) charactersIgnoringModifiers is the
            // native glyph ("ธ" for the T key), so matching it alone makes
            // ⌘T/⌘W/⇧⌘H dead whenever the input source is Thai. With ⌘ held,
            // `characters` carries the layout's Latin command plane — fall
            // back to it when the primary string isn't ASCII.
            var characters = event.charactersIgnoringModifiers?.lowercased()
            if characters?.allSatisfy(\.isASCII) != true {
                characters = event.characters?.lowercased()
            }
            guard let characters, characters.allSatisfy(\.isASCII) else { return event }
            // Only intercept in the main terminal window — never inside
            // sheets, auth panels, or the Settings window.
            //
            // Through the shared `isMainTerminalWindow`, not a second copy of
            // the same three tests. A review claimed the copy was a hole — a
            // SwiftUI sheet passing as the main window, so ⌘W would close a
            // tab behind an open form. Measured on this macOS with a probe app
            // of the same shape, it is not: the sheet comes back as a real
            // `NSSheet` (`isSheet == true`) and does NOT carry
            // `.fullSizeContentView`, so both the old copy and this helper
            // exclude it. What is left is the reason to share one predicate
            // anyway — two heuristics that must agree cannot be kept in step
            // by hoping.
            let isMainWindow = MainActor.assumeIsolated {
                guard let key = NSApp?.keyWindow else { return false }
                return isMainTerminalWindow(key)
            }
            guard isMainWindow else { return event }
            switch (flags, characters) {
            case (.command, "w"):
                MainActor.assumeIsolated { ConnectionCardView.took(event); AppModel.shared.closeCurrentTab() }
                return nil
            case (.command, "t"):
                MainActor.assumeIsolated { ConnectionCardView.took(event); AppModel.shared.newLocalTab() }
                return nil
            case ([.command, .shift], "h"):
                MainActor.assumeIsolated { ConnectionCardView.took(event); AppModel.shared.toggleHighlightCurrent() }
                return nil
            default:
                return event
            }
        }
    }
}
