import SwiftUI

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    /// The chrome fill as one dynamic NSColor. Built once so the identity
    /// check in syncFullscreen compares against the very object it assigned —
    /// and so didResize, which fires per frame, doesn't bridge a Color across
    /// on every tick.
    private static let chromeWindowColor = NSColor(Theme.chrome)

    /// The sidebar is a full-height column that owns the traffic-light row;
    /// the tab bar spans only the detail pane. (Before 2.3 (12) the tab bar
    /// ran the whole window width with the sidebar strictly below it — see
    /// ARCHITECTURE.md; the rule that survived is the one that matters: the
    /// sidebar's scroll content must still be clipped to its own slot.)
    private var mainLayout: some View {
        HStack(spacing: 0) {
            if model.sidebarShown {
                SidebarSlot(store: model.store)
                    // Clip to the sidebar's own slot. The outer
                    // .ignoresSafeArea(.top) lets the outline's scroll content
                    // draw upward into the titlebar row — with a short window
                    // you could scroll rows straight over the traffic lights.
                    // The search field is the hard edge.
                    .clipped()
                    .transition(.move(edge: .leading))
                SidebarResizeHandle()
                    .transition(.move(edge: .leading))
            }
            VStack(spacing: 0) {
                // In FRONT of the pane below (the user, 6.1 (2): on Home the
                // top bar's buttons took no clicks — Home's scroll view
                // reaches up into the titlebar row like the sidebar's does,
                // and as the later sibling it was hit first).
                TopBarView()
                    .zIndex(1)
                Rectangle()
                    .fill(Theme.chromeLine)
                    .frame(height: 1)
                DetailPane()
                    .clipped()
            }
        }
    }

    var body: some View {
        // Custom split layout (no NavigationSplitView): the top bar always
        // spans the full window width, and the sidebar lives strictly BELOW
        // it — it can never reach the traffic-light row, and showing/hiding
        // it is a plain subview swap with no hidden column animation.
        mainLayout
        .background(Theme.chrome)
        .frame(minWidth: 760, minHeight: 460)
        // Grab the actual hosting window and re-sync on every event that can
        // accompany a fullscreen change — including aborted restores that
        // never fire the will*/did* pair. Self-healing: the state is always
        // re-derived from the window's real styleMask.
        .background(WindowSyncAccessor { window in
            syncFullscreen(window)
        })
        // Pull the top bar into the titlebar row so the traffic lights and
        // session tabs share one line. Outermost on purpose: a .frame applied
        // after ignoresSafeArea mis-positions the expanded content. Only works
        // together with an empty NSToolbar in an earlier build. That toolbar
        // is gone and the trick still holds on its own — do not go looking
        // for code that no longer exists —
        // without a toolbar the titlebar backdrop covers content in this row.
        .ignoresSafeArea(.container, edges: .top)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)) { note in
            syncFullscreen(note.object as? NSWindow)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification)) { note in
            syncFullscreen(note.object as? NSWindow)
        }
        // The did* pair matters: styleMask only reflects the final state after
        // the transition ends (an aborted restore never fires will* cleanly).
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { note in
            syncFullscreen(note.object as? NSWindow)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { note in
            syncFullscreen(note.object as? NSWindow)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            syncFullscreen(note.object as? NSWindow)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResizeNotification)) { note in
            syncFullscreen(note.object as? NSWindow)
        }
    }

    private func syncFullscreen(_ window: NSWindow?) {
        guard let window, isMainTerminalWindow(window) else { return }
        // didResize fires per frame — write only when the value differs.
        if !window.titlebarAppearsTransparent {
            window.titlebarAppearsTransparent = true
        }
        // Fullscreen keeps a thin reserved strip above the content (the
        // titlebar reveal area) — paint it chrome instead of black so it
        // blends with the tab bar. Hover reveal briefly overlaying the tab
        // bar is standard macOS behavior (Chrome/VS Code do the same);
        // titlebar-accessory mirrors don't render in hiddenTitleBar windows.
        // didResize fires per frame during a resize — skip redundant writes.
        // The comparison is against THIS window, not a static cache of the
        // last colour painted: one cache is shared by every window the app
        // ever opens, so after the window was closed and reopened (Dock click)
        // the fresh one matched the cache and was never painted — its
        // fullscreen titlebar strip stayed the default window grey.
        if window.backgroundColor !== Self.chromeWindowColor {
            window.backgroundColor = Self.chromeWindowColor
        }
    }
}

/// Hands the hosting NSWindow to SwiftUI as soon as the view lands in one.
/// For syncFullscreen only (titlebar transparency + background colour, both
/// harmless on a sheet). The traffic-light spacer must NOT be keyed on this —
/// it keys on window identity in TopBarView, which is the only test that
/// cannot be fooled by a second window of any kind.
///
/// The three clauses are belt and braces, and measured: on this macOS a
/// SwiftUI sheet comes back as a real NSSheet (`isSheet == true`) and does not
/// carry `.fullSizeContentView` at all, so it fails twice over. An earlier
/// comment here asserted the opposite; a probe app of the same shape said
/// otherwise, and the extra clauses stay because a predicate this cheap should
/// not depend on which of those facts a future macOS keeps.
func isMainTerminalWindow(_ window: NSWindow) -> Bool {
    window.styleMask.contains(.fullSizeContentView)
        && !window.isSheet && window.sheetParent == nil && !(window is NSPanel)
}

private struct WindowSyncAccessor: NSViewRepresentable {
    let onWindow: (NSWindow) -> Void

    func makeNSView(context: Context) -> GrabberView {
        let view = GrabberView()
        view.onWindow = onWindow
        return view
    }

    func updateNSView(_ nsView: GrabberView, context: Context) {}

    final class GrabberView: NSView {
        var onWindow: ((NSWindow) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window {
                onWindow?(window)
            }
        }
    }
}

/// Thin draggable divider between sidebar and terminal pane.
/// The sidebar at the width its tree asks for (`SidebarWidth`): it watches
/// the store and the workspace shown, so a level made, moved in or switched
/// to widens it at once and removing it gives the user's width back.
struct SidebarSlot: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var store: HostStore
    @AppStorage(WorkspacePlan.storageKey) private var workspaceData: Data?
    @AppStorage(WorkspacePlan.selectionKey) private var selectedWorkspace = ""
    @AppStorage(OptimizationPlan.Feature.workspaces.key) private var workspacesOn = OptimizationPlan.Feature.workspaces.defaultOn

    private var levels: Int {
        let plan = WorkspacePlan.load(workspaceData)
        let tree = store.groupIndex
        return plan.levels(shown: plan.visibleRoots(plan.selection(selectedWorkspace, enabled: workspacesOn), index: tree), index: tree)
    }

    var body: some View {
        let levels = self.levels
        let floor = SidebarWidth.floor(levels: levels)
        SidebarView(store: store)
            .frame(width: SidebarWidth.shown(own: model.sidebarWidth, levels: levels))
            .onAppear { model.sidebarFloor = floor }
            .onChange(of: floor) { _, now in model.sidebarFloor = now }
    }
}

struct SidebarResizeHandle: View {
    @EnvironmentObject var model: AppModel
    @State private var dragStartWidth: CGFloat?
    /// The user's own width when the drag began (`SidebarWidth.dragged`).
    @State private var dragStartOwn: CGFloat = SidebarWidth.standard
    /// Tracks the pushed resize cursor so pop only runs when we pushed —
    /// if the sidebar collapses (⌘0) mid-hover the exit callback never fires.
    @State private var cursorPushed = false
    @State private var hovering = false
    @State private var dragging = false

    var body: some View {
        Rectangle()
            .fill(Theme.chromeLine)
            .frame(width: 1)
            .overlay(
                Color.clear
                    .frame(width: 9)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { value in
                                dragging = true
                                let base = dragStartWidth ?? max(model.sidebarWidth, model.sidebarFloor)
                                if dragStartWidth == nil { dragStartWidth = base; dragStartOwn = model.sidebarWidth }
                                model.sidebarWidth = SidebarWidth.dragged(own: dragStartOwn, floor: model.sidebarFloor, to: base + value.translation.width)
                            }
                            .onEnded { _ in
                                dragging = false
                                dragStartWidth = nil
                                // The hover-exit was suppressed mid-drag — if
                                // the pointer ended outside the strip, pop now.
                                if !hovering, cursorPushed {
                                    NSCursor.pop()
                                    cursorPushed = false
                                }
                                // Persist once per drag — the sidebarWidth
                                // didSet would hit UserDefaults every frame.
                                UserDefaults.standard.set(model.sidebarWidth, forKey: "sidebarWidth")
                            }
                    )
                    .onHover { inside in
                        hovering = inside
                        // Push/pop must pair up exactly — an unbalanced pop
                        // would steal another view's cursor. Mid-drag the
                        // pointer can outrun the 9pt strip — keep the cursor
                        // until the drag ends instead of pop/push flicker.
                        if inside, !cursorPushed {
                            NSCursor.resizeLeftRight.push()
                            cursorPushed = true
                        } else if !inside, cursorPushed, !dragging {
                            NSCursor.pop()
                            cursorPushed = false
                        }
                    }
                    // If the sidebar collapses (⌘0) mid-hover the hover-exit
                    // never fires — pop here or the cursor sticks app-wide.
                    .onDisappear {
                        dragging = false
                        if cursorPushed {
                            NSCursor.pop()
                            cursorPushed = false
                        }
                    }
            )
    }
}

struct DetailPane: View {
    @EnvironmentObject var model: AppModel

    /// The tree's padding: none. A lone (or zoomed) terminal's margin — 10 pt
    /// each side, Terminal.app's (measured on a 2× capture of a Terminal
    /// window, 5.0 (54)), 6 on top — is the pane tree's own since 6.0 (12)
    /// (`PaneVeil.margin`): the connection card's veil has to cover it, and
    /// padding out here left a bright frame round the dimmed terminal. A lone
    /// web / Files / Ping pane fills the area edge to edge. A split (D3,
    /// 2026-10-28): the tree keeps its own 5 pt (`PaneTreeView.outerMargin`)
    /// round the cards on its near-black backdrop; each card's own text inset
    /// (`paneTextInset`, 10) sits inside.
    static func inset(for workspace: WorkspaceState, model: AppModel) -> (leading: CGFloat, trailing: CGFloat, top: CGFloat) {
        (0, 0, 0)
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Theme.termBackground
                // Only the selected tab's terminal view is attached; hidden
                // tabs keep their scrollback in the Terminal model but hold
                // no full-size backing store and skip all drawing.
                // The selected WORKSPACE: one pane, or several split
                // (4.2 (7)). Hidden workspaces hold no views at all.
                if let workspace = model.selectedWorkspace {
                    let inset = Self.inset(for: workspace, model: model)
                    WorkspaceView(workspace: workspace, selectedSession: model.selectedID, leadingInset: inset.leading)
                        .padding(.leading, inset.leading)
                        .padding(.trailing, inset.trailing)
                        .padding(.top, inset.top)
                        .id(workspace.id)
                } else {
                    // 6.1: no tab open = Home (its own empty state included).
                    HomeView()
                }
                // A USB serial cable just plugged in (6.0 (14)): bottom right of
                // the terminal area — above the status bar, left of the AI panel.
                SerialArrivalCardOverlay()
                // A tab's stopwatch, Rack Fill: only when opened (6.1 (9)).
                FloatingToolsOverlay()
            }
            .aiPanel()
            if model.showStatusBar
                && (model.statusConnectionStyle != .off || model.statusShowSession || model.statusShowHints
                    || model.statusShowIP || model.statusShowClock
                    || model.statusShowFileServer || model.fileServerActive
                    || (model.fileTransferShown && model.statusShowTransfers)) {
                StatusBarView()
            } else if model.fileTransferShown && model.statusShowTransfers {
                StatusBarView(onlyTransfer: true)
            } else {
                FileServerHiddenAnchor()
            }
        }
        // ignoresSafeAreaEdges: [] is load-bearing — the default background
        // auto-expands into the (ignored) titlebar safe area and would paint
        // chrome OVER the tab bar living in that row.
        .background(Theme.chrome, ignoresSafeAreaEdges: [])
        .sheet(item: $model.quickConnect) { request in
            if request.addOnly {
                AddHostSheet(kind: request.kind, webPrefill: request.webPrefill, sshPrefill: request.sshPrefill,
                             groupName: request.groupName, startsOnJump: request.jumpServer, jumpVia: request.jumpVia)
            } else {
                QuickConnectSheet(kind: request.kind, addOnly: request.addOnly)
            }
        }
        .sheet(isPresented: $model.showFileTransfer) {
            FileTransferSheet()
        }
        .sheet(isPresented: $model.showTransferLog) {
            TransferLogView()
        }
        .sheet(isPresented: $model.showAddingHosts) {
            AddingHostsSheet()
        }
        .sheet(isPresented: $model.showWhatsNew) {
            WhatsNewView(selection: model.whatsNewSelection)
        }
        .sheet(isPresented: $model.showCredentials) {
            CredentialsSheet()
        }
        .sheet(item: $model.knownHostsRequest) { request in
            KnownHostsSheet(initialSearch: request.search)
        }
        .sheet(isPresented: $model.showLogSearch) {
            LogSearchSheet()
        }
        .sheet(isPresented: $model.showNetworkInfo) {
            NetworkInfoSheet()
        }
        .sheet(isPresented: $model.showSnippets) {
            SnippetsSheet(newText: model.snippetDraft)
                .onAppear { model.snippetDraft = nil }
        }
        .sheet(item: $model.snippetPick, onDismiss: { model.runAfterSheet() }) { request in
            SnippetPickerSheet(request: request)
        }
        .sheet(isPresented: $model.showBroadcast) {
            BroadcastSheet()
        }
        .sheet(item: $model.snippetVariables) { request in
            SnippetVariablesSheet(request: request)
        }
        .sheet(item: $model.historyRequest, onDismiss: { model.runAfterSheet() }) { request in
            CommandHistorySheet(request: request)
        }
        // Here and not on SidebarView: the sidebar is removed from the
        // hierarchy when hidden, and View → Reorder Groups… then set a flag
        // nobody was presenting — nothing happened, and the sheet popped up
        // unbidden the next time the sidebar was shown.
        .sheet(isPresented: $model.showReorderGroups) {
            ReorderGroupsSheet(store: model.store)
        }
        .sheet(item: $model.saveSplitTarget) { request in
            NamePromptSheet(title: "Save Split") { name in model.saveSplit(request, named: name) }
        }
        .sheet(item: $model.renameSplitTarget) { host in
            NamePromptSheet(title: "Rename Split", initialName: host.name) { name in model.renameSplit(host, to: name) }
        }
        .sheet(isPresented: $model.showRecentlyDeleted) {
            RecentlyDeletedSheet(store: model.store)
        }
        // Here for the same reason as Reorder Groups above: View → Add
        // Hosts… must work whether or not the sidebar is showing.
        .sheet(item: $model.addHostsRequest) { request in
            AddHostsSheet(request: request)
        }
        .sheet(item: $model.groupCredentialRequest) { request in
            GroupCredentialSheet(request: request)
        }
        .sheet(item: $model.shareLinkRequest) { request in
            ShareLinkSheet(request: request)
        }
        .sheet(item: $model.importLinkRequest) { request in
            ImportLinkSheet(request: request)
        }
        .sheet(isPresented: $model.showSharedLinks) {
            SharedLinksSheet()
        }
    }
}

/// Custom top bar replacing the system toolbar: our tab chips on the left,
/// the + menu pinned to the far right, full control over right-click menus.
struct TopBarView: View {
    @EnvironmentObject var model: AppModel
    @State private var isFullScreen = false
    /// The window this bar lives in. Fullscreen state is read from THIS
    /// window and healed only from ITS notifications. Identity, not a test by
    /// styleMask or class: whatever a sheet or panel happens to report on any
    /// given macOS, a window that is not this one has a styleMask that is
    /// never `.fullScreen`, and reading it put the 64 pt traffic-light spacer
    /// back in the middle of fullscreen.
    @State private var hostWindow: NSWindow?
    @State private var plusAnchor = MenuAnchorBox()
    /// Settings ▸ Optimization ▸ New Tab Button (6.1).
    @AppStorage(OptimizationPlan.newTabButtonKey) private var newTabButton = OptimizationPlan.NewTabButton.afterLastTab
    @AppStorage(OptimizationPlan.showHomeButtonKey) private var showHomeButton = true
    @AppStorage(OptimizationPlan.showSearchButtonKey) private var showSearchButton = true
    @AppStorage(OptimizationPlan.homePlaceKey) private var homePlace = OptimizationPlan.HomePlace.tabStrip

    // A Button that pops an NSMenu, not a borderless SwiftUI Menu: the
    // Menu's own control was smaller than the 26×24 hover box, so a click
    // near the box's edge lit it and then did nothing (the user, 5.0 (58):
    // "sometimes it does not click"). No key equivalents here: ⌘T and the
    // rest belong to the File menu.
    private var plusButton: some View {
        Button {
            NewItemMenu.pop(from: plusAnchor.view, model: model)
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 15, weight: .medium))
        }
        .buttonStyle(ChromeIconButtonStyle())
        .background(MenuAnchorView(box: plusAnchor))
        .accessibilityLabel("New")
    }

    var body: some View {
        HStack(spacing: 8) {
            // Room for the traffic lights sharing this row — hidden in
            // fullscreen, so no gap there. Switched on the will* notifications
            // below so the icons move DURING the system transition; a switch
            // on did* pops visibly after the animation settles.
            // The traffic lights sit over the SIDEBAR now, so the tab bar
            // only needs its own gap when the sidebar is closed.
            Spacer()
                .frame(width: (isFullScreen || model.sidebarShown) ? 0 : 64)
                .animation(.easeOut(duration: 0.18), value: isFullScreen)

            // Grouped: snug hit boxes with a small gap between them.
            HStack(spacing: 4) {
                Button {
                    model.toggleSidebar()
                } label: {
                    PanelToggleGlyph(trailing: false, open: model.sidebarShown)
                }
                .buttonStyle(ChromeIconButtonStyle())
                .accessibilityLabel("Toggle Sidebar")

                // Optimization ▸ Tab Bar (6.0 (40)): Search can go — ⌘K still
                // opens Quick Connect, from a hair-thin anchor in its place.
                Group {
                    if showSearchButton {
                        Button {
                            model.showQuickSearch = true
                        } label: {
                            ChromeSymbol("magnifyingglass")
                        }
                        .buttonStyle(ChromeIconButtonStyle())
                        .accessibilityLabel("Search")
                    } else {
                        Color.clear.frame(width: 1, height: 24)
                    }
                }
                // On the magnifier itself, so the arrow points at it (on the
                // group it pointed between the two buttons).
                .popover(isPresented: $model.showQuickSearch, arrowEdge: .bottom) {
                    QuickSearchView()
                        .environmentObject(model)
                }

                // Home in the top bar instead of the strip (Optimization).
                if showHomeButton, homePlace == .topBar {
                    Button {
                        model.showHome()
                    } label: {
                        ChromeSymbol(model.isShowingHome ? "house.fill" : "house")
                    }
                    .buttonStyle(ChromeIconButtonStyle(tint: model.isShowingHome ? Theme.accent : nil))
                    .help("Home (⇧⌘0)")
                    .accessibilityLabel("Home")
                }
            }

            // The window-border point is made up for on the whole row below,
            // so the icons and the chips share one centre line (6.1 (10)).
            // The strip fills what is left; the icons after it keep the left
            // group's 4 pt, so a ＋ held at the edge (`TabStripPlus`) sits
            // beside them as one of them (6.2 (15), the owner).
            HStack(spacing: 4) {
                TabStripView(compensateWindowBorder: false,
                             trailing: newTabButton == .afterLastTab ? AnyView(plusButton) : nil)
                    // Home as the strip's first chip sits the icon row's 4 pt from
                    // Search, not the 8 pt the row puts before the tabs (6.1 (10),
                    // the owner: "ดูระยะห่างด้วย").
                    .padding(.leading, showHomeButton && homePlace == .tabStrip ? -4 : 0)

                if newTabButton == .farRight { plusButton }

                // Optimize ▸ Tab Bar: Stopwatch / Rack Fill buttons, off by default (6.1 (9)).
                ToolBarButtons(place: .topBar)

                AIPanelToggleButton()
            }
        }
        .padding(.horizontal, 8)
        // The bar's first point is under the window's border, so centring in
        // the frame reads one point high (measured against the traffic
        // lights; it was the strip's own 2 pt until 6.1 (10), which left the
        // sidebar / Search icons a point above the Home chip and the tabs).
        .padding(.top, isFullScreen ? 0 : 2)
        .frame(height: 30)
        .background {
            // A double-click on the empty bar zooms (or minimizes) the window
            // the way the system's title bar does (6.2 (10), a user report).
            ChromeBackground(zone: .topBar).gesture(WindowDragGesture())
                .simultaneousGesture(TapGesture(count: 2).onEnded { TitleBarDoubleClick.perform() })
        }
        // A right-click anywhere on the bar that has no menu of its own —
        // the empty strip, the icons — is the ＋ menu at the pointer (6.1
        // (29), the owner: the Windows app had it and it comes back on all
        // three). A tab chip keeps its own menu (the innermost one wins),
        // which has New Tab ▸ too.
        .contextMenu {
            ForEach(Array(NewItemMenu.entries(model: model).enumerated()), id: \.offset) { _, entry in
                if let entry { Button(entry.title, action: entry.run) } else { Divider() }
            }
        }
        // Ground truth on attach: a restore straight into fullscreen may skip
        // the will/did notifications below (§2), and at onAppear the window
        // is not key yet — so read the styleMask of the window we land in.
        .background(WindowSyncAccessor { window in
            DispatchQueue.main.async {
                hostWindow = window
                // Stand in front of SwiftUI's delegate so the close button can
                // ask about live sessions while the window is still here.
                MainWindowCloseGuard.shared.attach(to: window)
                let actual = window.styleMask.contains(.fullScreen)
                if actual != isFullScreen { isFullScreen = actual }
                // The reading made before the window was known was not shared.
                mirrorFullScreen(isFullScreen)
            }
        })
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            healFullScreen(from: note)
        }
        // The spacer only shows with the sidebar closed, so a fullscreen flag
        // left stale by a transition that never finished (no did*/resize
        // after it) put the tab bar under the traffic lights exactly when the
        // sidebar folded (a user report, 5.0 (46); not reproduced here).
        // Re-read the window itself at that moment.
        .onChange(of: model.sidebarShown) { _, _ in
            guard let hostWindow else { return }
            let actual = hostWindow.styleMask.contains(.fullScreen)
            if actual != isFullScreen { isFullScreen = actual }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResizeNotification)) { note in
            healFullScreen(from: note)
        }
        // These four carry no styleMask reading of their own, so they must at
        // least be filtered by window — otherwise any OTHER window going
        // fullscreen moves this bar's traffic-light spacer.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)) { note in
            if isOurWindow(note) { isFullScreen = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification)) { note in
            if isOurWindow(note) { isFullScreen = false }
        }
        // Safety net for aborted/restored transitions that skip the will* pair.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { note in
            if isOurWindow(note) { isFullScreen = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { note in
            if isOurWindow(note) { isFullScreen = false }
        }
        // The sidebar's top gap reads the same state (`MainWindowFullScreen`).
        .onChange(of: isFullScreen, initial: true) { _, on in mirrorFullScreen(on) }
    }
}

extension TopBarView {
    /// Until the accessor has handed us our window there is nothing to compare
    /// against, and dropping the will*/did* pair of a restore straight into
    /// fullscreen is exactly the failure §2 warns about — so an unknown window
    /// still counts. Once we know ours, only it may move the spacer.
    private func isOurWindow(_ note: Notification) -> Bool {
        MainWindowFullScreen.counts(note.object as? NSWindow, host: hostWindow)
    }

    /// Only the main window's top bar shares its reading (`MainWindowFullScreen.writes`).
    private func mirrorFullScreen(_ on: Bool) {
        guard MainWindowFullScreen.writes(host: hostWindow, isMain: isMainTerminalWindow) else { return }
        MainWindowFullScreen.shared.set(on)
    }

    /// The spacer for the traffic lights must match what the window IS, not
    /// what the last notification said. A restore into fullscreen used to
    /// leave a 64 pt gap with no buttons behind it until the next toggle.
    /// Only OUR window counts — see `hostWindow`.
    private func healFullScreen(from note: Notification) {
        guard let window = note.object as? NSWindow, let hostWindow, window === hostWindow else { return }
        let actual = window.styleMask.contains(.fullScreen)
        // didResize fires per frame — write only when it differs.
        if actual != isFullScreen { isFullScreen = actual }
    }
}


/// Line-art sheep in the icon-D style: scalloped wool ring with the ❯_ face,
/// strokes only — no background tile.
/// The ＋ menu (top bar), and the same list as Right-click ▸ New Tab on the
/// tab strip — ONE list (`entries`), so the two never drift apart.
@MainActor enum NewItemMenu {
    struct Entry {
        let title: String
        let run: () -> Void
    }

    /// nil = a separator.
    static func entries(model: AppModel) -> [Entry?] {
        func item(_ title: String.LocalizationValue, _ run: @escaping () -> Void) -> Entry? {
            Entry(title: String(localized: title), run: run)
        }
        // Settings ▸ Optimization ▸ Features: a kind switched off is not offered.
        func on(_ feature: OptimizationPlan.Feature) -> Bool { OptimizationPlan.Feature.isOn(feature) }
        return [
            item("New Terminal Tab") { model.newLocalTab() },
            nil,
            item("New SSH Tab…") { model.openQuickConnect(.ssh) },
        ] + [
            on(.serial) ? item("New Serial Tab…") { model.openQuickConnect(.serial) } : nil,
            // Telnet under Jump Server (the user, 6.0 (56)).
            on(.jumpServers) ? item("New Jump Server…") { model.openAddHost(jumpServer: true) } : nil,
            on(.telnet) ? item("New Telnet Tab…") { model.openQuickConnect(.telnet) } : nil,
        ].compactMap { $0 }.map(Optional.some) + [
            nil,
            item("New Web Tab") { model.newWebTab() },
            item("New RDP Tab…") { model.openQuickConnect(.rdp) },
            item("New VNC Tab…") { model.openQuickConnect(.vnc) },
            item("New Ping Tab") { model.openPing(inNewTab: true) },
            // Only what opens a TAB: the client is a Files tab; the server is a
            // popover with its own place (status bar, File menu).
            item("Transfer Client…") { model.showFileTransfer = true },
        ]
    }

    static func pop(from anchor: NSView?, model: AppModel) {
        guard let anchor else { return }
        let menu = NSMenu()
        for entry in entries(model: model) {
            if let entry { menu.addItem(MenuAction(title: entry.title, run: entry.run)) } else { menu.addItem(.separator()) }
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.height + 4), in: anchor)
    }
}

/// Right-click ▸ New Tab (6.0 (27), as on Windows): the ＋ menu's entries.
struct NewTabSubmenu: View {
    var body: some View {
        Menu("New Tab") {
            ForEach(Array(NewItemMenu.entries(model: AppModel.shared).enumerated()), id: \.offset) { _, entry in
                if let entry { Button(entry.title, action: entry.run) } else { Divider() }
            }
        }
    }
}

/// Holds the NSView a SwiftUI control sits on, so an NSMenu can pop under it.
final class MenuAnchorBox {
    weak var view: NSView?
}

struct MenuAnchorView: NSViewRepresentable {
    let box: MenuAnchorBox
    final class Flipped: NSView { override var isFlipped: Bool { true } }
    func makeNSView(context: Context) -> NSView { let v = Flipped(); box.view = v; return v }
    func updateNSView(_ nsView: NSView, context: Context) { box.view = nsView }
}

struct SheepLineMark: View {
    var body: some View {
        Canvas { context, size in
            let s = min(size.width, size.height)
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let shading = GraphicsContext.Shading.color(Theme.accent)

            // Wool ring: cloud bumps around a circle, each its own subpath.
            let bumps = 12
            let ringRadius = s * 0.355
            let bumpRadius = ringRadius * .pi / CGFloat(bumps) * 1.2
            let halfSpan: CGFloat = 1.85
            var wool = Path()
            for i in 0..<bumps {
                let angle = CGFloat(i) / CGFloat(bumps) * 2 * .pi
                let bumpCenter = CGPoint(
                    x: center.x + cos(angle) * ringRadius,
                    y: center.y + sin(angle) * ringRadius
                )
                let startAngle = angle - halfSpan
                wool.move(to: CGPoint(
                    x: bumpCenter.x + cos(startAngle) * bumpRadius,
                    y: bumpCenter.y + sin(startAngle) * bumpRadius
                ))
                wool.addArc(
                    center: bumpCenter, radius: bumpRadius,
                    startAngle: .radians(Double(startAngle)),
                    endAngle: .radians(Double(angle + halfSpan)),
                    clockwise: false
                )
            }
            context.stroke(wool, with: shading, style: StrokeStyle(
                lineWidth: s * 0.04, lineCap: .round, lineJoin: .round))

            // Face: ❯ eye and _ mouth.
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: center.x + x * s, y: center.y + y * s)
            }
            var face = Path()
            face.move(to: pt(-0.15, -0.11))
            face.addLine(to: pt(-0.04, -0.02))
            face.addLine(to: pt(-0.15, 0.07))
            face.move(to: pt(0.03, 0.07))
            face.addLine(to: pt(0.16, 0.07))
            context.stroke(face, with: shading, style: StrokeStyle(
                lineWidth: s * 0.055, lineCap: .round, lineJoin: .round))
        }
    }
}

struct EmptyPaneView: View {
    @EnvironmentObject var model: AppModel
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 14) {
            // The Dock icon's own sheep-cloud, without its tile (the user's
            // pick, 6.0 (10)): the app has one face.
            Image("SheepCloud")
                .resizable()
                .interpolation(.high)
                .frame(width: 64, height: 64)
                .padding(10)
                .opacity(hovering ? 1.0 : 0.8)
            Text("⌘T or click to open a new terminal")
                .font(.system(size: 13, design: .monospaced))
        }
        .foregroundStyle(hovering ? Theme.tabText : Theme.dimText)
        // Click target = the sheep + caption block only, with a little
        // breathing room — not the entire empty pane.
        .padding(20)
        .contentShape(RoundedRectangle(cornerRadius: 16))
        .onTapGesture {
            model.newLocalTab()
        }
        .onHover { inside in
            hovering = inside
        }
    }
}
