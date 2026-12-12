import AppKit
import SwiftUI

/// Sidebar chrome: search field on top, buttons on the bottom, and the row
/// list in between. The rows themselves are an NSOutlineView
/// (`SidebarOutline.swift`) — SwiftUI's List could not do drag-to-reorder
/// without the drop always looking like it drifted into place.
struct SidebarView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var store: HostStore
    @State private var searchText = ""
    /// ↑/↓/Return in the search field -> the outline's selection (the caret
    /// stays in the field).
    @State private var keyBridge = SidebarKeyBridge()
    /// The search field's focus lights the group level bars (`GroupTree.barsActive`).
    @FocusState private var searchFocused: Bool
    @AppStorage(GroupTree.groupColorsKey) private var groupColors = GroupTree.groupColorsDefault
    @AppStorage(HostBadgeStyle.key) private var badgeStyle = HostBadgeStyle.coloured
    @AppStorage(OptimizationPlan.Feature.environmentTags.key) private var environmentTags = OptimizationPlan.Feature.environmentTags.defaultOn
    @State private var renameTarget: HostGroup?
    @State private var editTarget: Host?
    /// TopBarView's fullscreen state (its own window only, healed from it —
    /// `MainWindowFullScreen`), so the gap changes DURING the system
    /// transition and never for another window.
    @ObservedObject private var mainFullScreen = MainWindowFullScreen.shared
    @State private var collapsedGroups: Set<UUID> = Self.loadCollapsedGroups()
    /// Subgroups that are OPEN (they start shut, each opens on its own).
    @State private var openSubgroups: Set<UUID> = Self.loadOpenSubgroups()
    @State private var menuAnchor = MenuAnchorBox()
    /// The group an "Add Subgroup…" from a group's menu makes a subgroup in.
    /// Workspaces (6.1 (16)): the plan (synced) and which one this Mac shows.
    @AppStorage(WorkspacePlan.storageKey) private var workspaceData: Data?
    @AppStorage(WorkspacePlan.selectionKey) private var selectedWorkspace = ""
    /// Workspaces off (6.2 (11)): one list, no picker, no Move to Workspace.
    @AppStorage(OptimizationPlan.Feature.workspaces.key) private var workspacesOn = OptimizationPlan.Feature.workspaces.defaultOn
    @State private var workspacePrompt: WorkspacePrompt?
    @AppStorage("showRecents") private var showRecents = true
    @AppStorage("recentsShown") private var recentsShown = 5

    /// What a workspace name prompt is for.
    enum WorkspacePrompt: Identifiable {
        /// A new workspace; the top-level group (id) it was asked from moves there.
        case new(groupID: UUID?)
        /// Manage Workspaces…: every workspace's name and abbreviation, New, Delete.
        case manage
        var id: String {
            switch self {
            case .new(let group): return "new-\(group?.uuidString ?? "")"
            case .manage: return "manage"
            }
        }
    }

    private var workspacePlan: WorkspacePlan { WorkspacePlan.load(workspaceData) }
    /// nil = All Workspaces.
    private var workspaceSelection: UUID? { workspacePlan.selection(selectedWorkspace, enabled: workspacesOn) }

    private static let collapsedKey = "collapsedGroups"
    private static let openSubgroupsKey = "openSubgroups"
    /// Before 6.0 (12) a SECTION's fold lived here as "<groupID>/<label>".
    /// Subgroups now start shut, so there is nothing to carry over: the key
    /// is dropped on the next write.
    private static let legacySectionsKey = "collapsedHostSections"

    private static func loadCollapsedGroups() -> Set<UUID> {
        let strings = UserDefaults.standard.stringArray(forKey: collapsedKey) ?? []
        return Set(strings.compactMap(UUID.init(uuidString:)))
    }

    private static func loadOpenSubgroups() -> Set<UUID> {
        let strings = UserDefaults.standard.stringArray(forKey: openSubgroupsKey) ?? []
        return Set(strings.compactMap(UUID.init(uuidString:)))
    }

    /// Shared confirmation for the sidebar's destructive actions. Defaults to
    /// Cancel so Return does not delete anything.
    private func confirmDelete(message: String, detail: String) -> Bool {
        let alert = SheepAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        alert.informativeText = detail
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.addButton(withTitle: String(localized: "Delete"))
        return alert.sheepStyled().runModal() == .alertSecondButtonReturn
    }

    /// The other two ways a rename can fail. Deferred a turn like
    /// `reportNameTaken`, and for the same reason: the prompt sheet is still
    /// on screen when its commit closure runs.
    private func reportRenameProblem(_ detail: String,
                                     title: String = String(localized: "The group was not renamed.")) {
        DispatchQueue.main.async {
            let alert = SheepAlert()
            alert.alertStyle = .warning
            alert.messageText = title
            alert.informativeText = detail
            alert.addButton(withTitle: String(localized: "OK"))
            alert.sheepStyled().runModal()
        }
    }

    /// Makes a group — at the top level, or a subgroup of `parent` — and
    /// says WHY when the store refuses. HostStore refuses a duplicate name
    /// and says nothing, so creating onto a name that is taken looked like
    /// the sheet had simply been ignored.
    private func createGroup(named rawName: String, in parent: HostGroup?, icon: GroupIcon? = nil, color: GroupIconColor? = nil) {
        // The CLEANED name, because that is what `addGroup` compares and
        // stores: a 90-character name whose first 64 characters are already a
        // group's, or "Lab\u{0}", was refused in there and the sheet simply
        // closed with nothing created.
        let name = HostStore.cleanGroupName(rawName)
        let failed = String(localized: "The group was not created.")
        guard !name.isEmpty else {
            reportRenameProblem(String(localized: "The name has no usable characters."), title: failed)
            return
        }
        guard !store.nameTaken(name, under: parent?.id, except: nil) else {
            reportNameTaken(name)
            return
        }
        guard let created = store.addGroup(named: name, parent: parent?.id) else {
            reportRenameProblem(parent.map { String(localized: "“\($0.name)” is no longer there, or is already \(GroupTree.userDepth) levels deep.") }
                                    ?? String(localized: "The name has no usable characters."),
                                title: failed)
            return
        }
        // The icon and colour picked in the prompt (6.0 (44)).
        if icon != nil || color != nil { store.setIcon(icon, color: color, forGroup: created) }
        // A new top-level group goes in the workspace being shown, so it does not vanish.
        if parent == nil, let shown = workspaceSelection, shown != WorkspacePlan.defaultID {
            WorkspaceDefaults.update { $0.assign(root: created, to: shown) }
        }
        // A new subgroup is put where it can be seen.
        if let parent {
            collapsedGroups.remove(parent.id)
            if parent.parentID != nil, !openSubgroups.contains(parent.id) {
                openSubgroups = SidebarLayout.toggledOpen(parent.id, in: openSubgroups, groups: store.groups)
            }
        }
    }

    /// "N hosts and M subgroups go with it." — the subtree a delete takes.
    static func deleteDetail(hosts: Int, subgroups: Int) -> String {
        switch (hosts, subgroups) {
        case (0, 0): return String(localized: "The group is empty.")
        // Until 6.1 (28) these ended "…cannot be undone": a delete is kept 30 days now.
        case (_, 0): return String(localized: "\(hosts) hosts go with it.") + " " + String(localized: "Kept in Recently Deleted for 30 days.")
        default: return String(localized: "\(hosts) hosts and \(subgroups) subgroups go with it.") + " " + String(localized: "Kept in Recently Deleted for 30 days.")
        }
    }

    /// HostStore refuses a duplicate group name and says nothing, so renaming
    /// onto a name that is taken looked like the sheet had simply been
    /// ignored. Deferred a turn: the prompt sheet is still on screen when its
    /// commit closure runs, and an alert stacked on a sheet is a mess.
    private func reportNameTaken(_ name: String, title: String? = nil) {
        DispatchQueue.main.async {
            let alert = SheepAlert()
            alert.alertStyle = .warning
            // The default says what is wrong with the NAME; a caller that
            // knows what failed can say that instead and put the name in the
            // line below, which is how every other refusal here reads.
            alert.messageText = title ?? String(localized: "The name “\(name)” is already used.")
            let clash = String(localized: "Two groups in one place cannot share a name.")
            alert.informativeText = title == nil ? clash : String(localized: "“\(name)” is already used here.")
            alert.addButton(withTitle: String(localized: "OK"))
            alert.sheepStyled().runModal()
        }
    }

    /// The ONE writer. Every change to `collapsedGroups` — a row toggled in
    /// the outline, the collapse-all button, a delete, the prune below — goes
    /// through the same @State, so the `.onChange` on the outline sees all of
    /// them. The call sites used to persist as well, which meant two writes
    /// for one change and one more place to forget.
    private func persistCollapsed() {
        // Sorted, like the sections twin: a Set's order is not stable, so
        // the plist churned on every write for no change anyone made.
        UserDefaults.standard.set(collapsedGroups.map(\.uuidString).sorted(),
                                  forKey: Self.collapsedKey)
        // Its sections are subgroups now, and their folds are in the line above.
        UserDefaults.standard.removeObject(forKey: Self.legacySectionsKey)
        UserDefaults.standard.set(openSubgroups.map(\.uuidString).sorted(), forKey: Self.openSubgroupsKey)
    }

    /// Drops ids of groups that no longer exist so the collapsed set
    /// can't accumulate stale UUIDs (e.g. after a delete on another
    /// running copy of the app).
    private func pruneCollapsedGroups() {
        let valid = Set(store.groups.map(\.id))
        let pruned = collapsedGroups.intersection(valid)
        if pruned != collapsedGroups {
            collapsedGroups = pruned
        }
        let openPruned = openSubgroups.intersection(valid)
        if openPruned != openSubgroups { openSubgroups = openPruned }
    }

    /// Space above the search field. The sidebar owns the titlebar row, so
    /// windowed mode has to clear the traffic lights; macOS hides those in
    /// fullscreen, where the field sits flush to the top instead.
    private var topGap: CGFloat { mainFullScreen.isOn ? 8 : 36 }

    /// True only when there is nothing left to fold — every top-level group
    /// folded and no subgroup open. The button reads "Expand all" exactly
    /// then; anything still open means there is more to collapse, so the
    /// first press finishes the job rather than undoing it.
    private var everythingCollapsed: Bool {
        let tops = Set(GroupTree.children(of: nil, in: store.groups).map(\.id))
        return !tops.isEmpty && tops.isSubset(of: collapsedGroups) && openSubgroups.isEmpty
    }

    private var searchConnectTarget: Host? {
        ConnectParser.parseConnectBox(searchText)
    }

    var body: some View {
        SidebarOutline(
            store: store,
            model: model,
            searchText: searchText,
            connectTarget: searchConnectTarget,
            showRecents: showRecents,
            recentsShown: recentsShown,
            collapsedGroups: $collapsedGroups,
            openSubgroups: $openSubgroups,
            onEditHost: { host in
                // A kind this build does not know is kept, never rewritten.
                // A saved split has a name and nothing else to edit.
                if host.kind == .unsupported { model.refuseUnsupported(host) }
                else if host.kind == .split { model.renameSplitTarget = host }
                else { editTarget = host }
            },
            onRenameGroup: { renameTarget = firstGroup(withID: $0.id) },
            onReorderGroups: { model.showReorderGroups = true },
            onDeleteGroup: { group in
                if let original = firstGroup(withID: group.id) {
                    // Deleting a group takes every host in it. That is the
                    // largest single loss the sidebar can cause and it had no
                    // confirmation at all, while deleting one credential did.
                    // Its subgroups go with it, so the count is the subtree's.
                    let hosts = HostStore.hostCount(ofGroupIDs: [original.id], in: store.groups)
                    let subgroups = HostStore.subgroupCount(ofGroupIDs: [original.id], in: store.groups)
                    guard confirmDelete(
                        message: String(localized: "Delete “\(original.name)”?"),
                        detail: Self.deleteDetail(hosts: hosts, subgroups: subgroups)
                    ) else { return }
                    // Forget its collapsed state too — a stale id would
                    // linger in UserDefaults forever.
                    collapsedGroups.subtract(GroupTree.subtreeIDs(of: original.id, in: store.groups))
                    store.deleteGroup(original)
                }
            },
            onExportGroup: { group in
                if let original = firstGroup(withID: group.id) {
                    model.exportGroup(original)
                }
            },
            onShareGroup: { model.showShareLink(groupID: $0.id) },
            onAddHosts: { model.showAddHosts(groupID: $0.id) },
            onAddHost: { model.openAddHost(inGroup: $0) },
            onSetGroupCredential: { model.showGroupCredential(groupID: $0.id) },
            onDeleteGroups: { ids in
                // The multi-group menu asked once, for all of them.
                collapsedGroups.subtract(ids.flatMap { GroupTree.subtreeIDs(of: $0, in: store.groups) })
                store.deleteGroups(withIDs: ids)
            },
            onNewSubgroup: { model.newSubgroupTarget = firstGroup(withID: $0.id) },
            groupColors: groupColors,
            badgeStyle: badgeStyle,
            environmentTags: environmentTags,
            keyBridge: keyBridge,
            visibleRoots: visibleRoots,
            workspacePlan: workspacePlan,
            workspacesOn: workspacesOn,
            onMoveToWorkspace: moveToWorkspace,
            onNewWorkspace: askNewWorkspace
        )
        // Not only on appear: a Remove Section (or a rename) leaves its key
        // behind, and making a heading with that name again brought it back
        // FOLDED. Idempotent, and it goes
        // through the same one writer, so running it on every store change
        // costs a set comparison.
        .onChange(of: store.revision) { _, _ in pruneCollapsedGroups() }
        // A restore wrote the fold keys into UserDefaults, but these two are
        // @State seeded ONCE at init: without this the restored folds never
        // appeared, and the prune above (fired by the reload's revision bump)
        // wrote the pre-restore set straight back over them. Posted before the
        // stores reload, so this runs first.
        .onReceive(NotificationCenter.default.publisher(for: .sheepTermConfigurationRestored)) { _ in
            collapsedGroups = Self.loadCollapsedGroups()
            openSubgroups = Self.loadOpenSubgroups()
        }
        .onChange(of: collapsedGroups) { _, _ in persistCollapsed() }
        .onChange(of: openSubgroups) { _, _ in persistCollapsed() }
        .onAppear {
#if DEBUG
            // SHEEPTERM_DEBUG_SHEET=edithost:<uuid> (scratch runs): Edit Host on that saved host.
            if let sheet = ProcessInfo.processInfo.environment["SHEEPTERM_DEBUG_SHEET"], sheet.hasPrefix("edithost:"),
               let id = UUID(uuidString: String(sheet.dropFirst("edithost:".count))) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { editTarget = model.savedHost(id: id) }
            }
            // SHEEPTERM_DEBUG_BARS_ACTIVE=n (scratch shots): the level bars lit n s in, as
            // with the pointer over the sidebar, without moving the real pointer; -n = the
            // pointer reported OUT n s in (a dim shot while the real pointer rests on the window).
            if let after = ProcessInfo.processInfo.environment["SHEEPTERM_DEBUG_BARS_ACTIVE"].flatMap(Double.init) {
                DispatchQueue.main.asyncAfter(deadline: .now() + abs(after)) { keyBridge.barActivity.pointerInside = after >= 0 }
            }
#endif
            pruneCollapsedGroups()
        }
        // [] is load-bearing: default backgrounds auto-expand into the
        // titlebar safe area and would paint over the tab bar above.
        .background { ChromeBackground(zone: .sidebar) }
        .safeAreaInset(edge: .top, spacing: 0) {
            // The sidebar is full height in every mode and owns the titlebar row, so the search
            // field keeps the same small top gap everywhere.
            VStack(spacing: 4) {
                Color.clear.frame(height: topGap)
                // The workspace lives IN the search field, as its scope
                // (6.1 (24), design B — the owner's pick after a title in the
                // traffic lights' row read badly in full screen), with a
                // small caption over it saying what it is. Always there,
                // General alone included (6.1 (57), the owner: "ให้ขึ้นไว้เลย"
                // — was: only once there was more than General), so the
                // first workspace can be made from its Manage Workspaces….
                Text("Workspace")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, SidebarMetrics.boxInset + 4)
                    .padding(.bottom, -1)
                    .accessibilityHidden(true)
                searchField
            }
            .padding(.bottom, 4)
            // [] keeps this from expanding up over the tab bar (titlebar row).
            .background { ChromeBackground(zone: .sidebar) }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            bottomBar
        }
        // The pointer anywhere over the sidebar — list, search field, bottom
        // bar — lights the level bars; leaving dims them again.
        .onHover { inside in keyBridge.barActivity.pointerInside = inside }
        .onChange(of: searchFocused) { _, focused in keyBridge.barActivity.focusedSearch = focused }
        .sheet(isPresented: $model.showNewGroup) {
            NamePromptSheet(title: "New Group", confirmLabel: "Create", iconAutoRGB: GroupTree.levelColor(depth: 1)) { rawName, icon, color in
                createGroup(named: rawName, in: nil, icon: icon, color: color)
            }
        }
        .sheet(item: $model.newSubgroupTarget) { parent in
            // Names the parent, and its words differ from New Group's: the
            // two prompts must not read alike (the user: they confused people).
            NamePromptSheet(title: "Add Subgroup to “\(parent.name)”", confirmLabel: "Add",
                            iconAutoRGB: GroupTree.levelColor(depth: GroupTree.depth(of: parent.id, in: store.groups) + 1)) { rawName, icon, color in
                createGroup(named: rawName, in: parent, icon: icon, color: color)
            }
        }
        .sheet(item: $workspacePrompt, content: workspacePromptSheet)
        .sheet(item: $renameTarget) { group in
            NamePromptSheet(title: "Rename Group", initialName: group.name) { rawName in
                // Cleaned first, for the same reason as New Group above.
                let name = HostStore.cleanGroupName(rawName)
                guard !store.renameGroup(group, to: name) else { return }
                // A false result also means "the group is gone" (deleted in
                // another window), which is not worth a word.
                if name.isEmpty {
                    reportRenameProblem(String(localized: "The name has no usable characters."),
                                        title: String(localized: "The group was not renamed."))
                } else if store.nameTaken(name, under: group.parentID, except: group.id) {
                    reportNameTaken(name)
                }
            }
        }
        .sheet(item: $model.groupIconTarget) { group in
            GroupIconSheet(group: group)
        }
        .sheet(item: $editTarget) { host in
            if host.kind == .web {
                WebHostSheet(mode: .edit(host))
            } else {
                HostEditSheet(host: host)
            }
        }
        // The model knows which of these sheets are up, so no path hides the
        // sidebar (and them) meanwhile; gone from the tree = none of them up.
        .onChange(of: ownSheets, initial: true) { _, up in model.sidebarSheets = up }
        // Only a sidebar that is really gone clears the set: one sliding out
        // (⌘0) can be told it disappeared after the sidebar that replaced it
        // already reported a sheet of its own (New Group right after ⌘0).
        .onDisappear { if !model.sidebarShown { model.sidebarSheets = [] } }
    }

    private var ownSheets: Set<SheetGate.SidebarSheet> {
        SheetGate.sidebarSheets(editHost: editTarget != nil, renameGroup: renameTarget != nil,
                                newGroup: model.showNewGroup, newSubgroup: model.newSubgroupTarget != nil,
                                groupIcon: model.groupIconTarget != nil, workspace: workspacePrompt != nil)
    }

    /// The bottom bar (5.0 (7)): the Sync account at the left (Sign In, or
    /// the user's avatar), and everything else behind one ≡ menu at the
    /// right — New Group, Add Hosts, Reorder, Expand/Collapse all. Two
    /// controls fit at the 200 pt minimum width without dropping labels.
    private var bottomBar: some View {
        HStack(spacing: 10) {
            SyncAccountButton()
            Spacer()
            // A Button that pops an NSMenu, not a SwiftUI Menu: a borderless
            // Menu only answered on its glyph, so the box's edges did nothing.
            // The menu is the right-click-on-empty-space one (+ Reorder Groups…).
            Button {
                let menu = SidebarAddMenu.build(model: model, groups: store.groups, allFolded: everythingCollapsed,
                                     reorder: { model.showReorderGroups = true }) { fold in
                    if fold {
                        collapsedGroups = Set(GroupTree.children(of: nil, in: store.groups).map(\.id))
                        openSubgroups = []
                    } else {
                        collapsedGroups = []
                        openSubgroups = Set(store.groups.filter { $0.parentID != nil }.map(\.id))
                    }
                }
                // Above the button (the bar is the window's bottom edge); the
                // anchor is flipped, so its top is y = 0.
                menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -menu.size.height - 4), in: menuAnchor.view)
            } label: {
                // Drawn, not the SF Symbol: line.3.horizontal at this size
                // packs its three strokes ~2 pt apart and reads as one block.
                Image(nsImage: Self.menuGlyph)
            }
            .buttonStyle(ChromeIconButtonStyle())
            .background(MenuAnchorView(box: menuAnchor))
            .accessibilityLabel("Groups and Hosts")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background { ChromeBackground(zone: .sidebar) }
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Theme.chromeLine)
                .frame(height: 1)
        }
    }

    /// Three 14 × 1.5 pt strokes with 4 pt of air between them (2 pt read
    /// as too heavy beside the other bar glyphs).
    private static let menuGlyph: NSImage = {
        let image = NSImage(size: NSSize(width: 14, height: 14), flipped: false) { _ in
            NSColor.black.setFill()
            for y in [0.75, 6.25, 11.75] {
                NSBezierPath(roundedRect: NSRect(x: 0, y: y, width: 14, height: 1.5),
                             xRadius: 0.75, yRadius: 0.75).fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }()

    /// The workspace picker above the search field (6.1 (16)): the chosen
    /// one's name; the menu switches, makes, renames and deletes. Deleting
    /// puts its groups back in General — no host or group is touched.
    /// The workspace as a chip at the head of the search field: its name
    /// and a small arrow on a lighter pill (6.1 (24), design B). The list has
    /// every workspace, All, then Manage Workspaces… (`WorkspacesSheet`). The chip shows the SHORT form (`WorkspacePlan.label`:
    /// the user's own abbreviation, else one made from the name; at most 4 letters) at one fixed width, so the field's typing room
    /// never changes with the name (6.1 (25), the owner); the full name is
    /// the tooltip and what the list shows.
    /// Four wide capitals, the arrow and the chip's own padding.
    static let workspaceChipWidth: CGFloat = 58

    private var workspacePicker: some View {
        let plan = workspacePlan
        let selection = workspaceSelection
        let current = selection.flatMap { id in plan.workspaces.first { $0.id == id } }
        let title = current?.name ?? String(localized: "All Workspaces")
        let chipLabel = current.map(WorkspacePlan.label) ?? WorkspacePlan.short(String(localized: "All"))
        return Menu {
            ForEach(plan.workspaces) { workspace in
                Toggle(workspace.name, isOn: Binding(get: { selection == workspace.id },
                                                     set: { if $0 { selectedWorkspace = workspace.id.uuidString } }))
            }
            Toggle("All Workspaces", isOn: Binding(get: { selection == nil },
                                                   set: { if $0 { selectedWorkspace = WorkspacePlan.allValue } }))
            Divider()
            // New, Rename and Delete are one sheet in the middle of the
            // window (6.1 (27), the owner), not three lines here.
            Button("Manage Workspaces…") { workspacePrompt = .manage }
        } label: {
            HStack(spacing: 3) {
                Text(chipLabel)
                    .font(.system(size: 11, weight: .semibold)).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.down")
                    .font(.system(size: 7.5, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 6)
            .frame(width: Self.workspaceChipWidth, height: 20)
            .background(RoundedRectangle(cornerRadius: 5).fill(Theme.ink.opacity(0.10)))
            .contentShape(Rectangle())
        }
        // A plain button, not `.borderlessButton`: that style lays the label
        // out itself (the arrow first).
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(title)
        .accessibilityLabel("Workspace")
    }

    private var visibleRoots: Set<UUID>? { workspacePlan.visibleRoots(workspaceSelection, groups: store.groups) }

    private func moveToWorkspace(_ root: UUID, _ workspace: UUID) {
        WorkspaceDefaults.update { $0.assign(root: root, to: workspace) }
    }

    private func askNewWorkspace(_ groupID: UUID?) { workspacePrompt = .new(groupID: groupID) }

    @ViewBuilder private func workspacePromptSheet(_ prompt: WorkspacePrompt) -> some View {
        switch prompt {
        case .new(let groupID):
            WorkspaceNameSheet(title: "New Workspace", confirmLabel: "Create") { rawName, code in
                var made: UUID?
                WorkspaceDefaults.update { plan in
                    guard let id = plan.add(named: rawName, code: code) else { return false }
                    made = id
                    if let groupID { plan.assign(root: groupID, to: id) }
                    return true
                }
                if let made { selectedWorkspace = made.uuidString } else { reportWorkspaceName(rawName) }
            }
        case .manage:
            WorkspacesSheet(plan: workspacePlan) { drafts, opened in
                // Applied to the plan as it is NOW, not as it was when the
                // sheet opened: a group filed meanwhile (Sync, an import)
                // keeps its place.
                WorkspaceDefaults.update { plan in
                    guard let saved = plan.applying(drafts, opened: opened), saved != plan else { return false }
                    plan = saved
                    return true
                }
            }
        }
    }

    private func reportWorkspaceName(_ raw: String) {
        let name = HostStore.cleanGroupName(raw)
        reportRenameProblem(name.isEmpty ? String(localized: "The name has no usable characters.")
                                         : String(localized: "A workspace named “\(name)” already exists."),
                            title: String(localized: "The workspace was not saved."))
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            if workspacesOn { workspacePicker }
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            // "Search" only (6.1 (54), the owner: "233 แต่เป็น Search พอ"):
            // the longer hint was cut at the edge in a narrow sidebar.
            // user@host still connects from here (`searchConnectTarget`).
            TextField("Search", text: $searchText)
                .focused($searchFocused)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .noAutoFill()
                // Spotlight-style: ↑/↓ move the outline's selection through
                // the matches while the caret stays here, so typing goes on.
                .onKeyPress(.downArrow) {
                    keyBridge.move(1)
                    return .handled
                }
                .onKeyPress(.upArrow) {
                    keyBridge.move(-1)
                    return .handled
                }
                .onSubmit {
                    // A host the arrows selected opens like Return in the
                    // outline; otherwise Return is what it always was.
                    if keyBridge.activateSelection() { return }
                    if let target = searchConnectTarget {
                        connect(to: target)
                    }
                }
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear Search")
            }
        }
        // The field is 3 pt from the chip on three sides.
        .padding(.leading, 3)
        .padding(.trailing, 8)
        .padding(.vertical, 3)
        .background { ControlFill(zone: .sidebar) }
        .padding(.horizontal, 10)
    }

    private func firstGroup(withID id: UUID) -> HostGroup? {
        store.groups.first { $0.id == id }
    }

    private func connect(to target: Host) {
        model.open(host: target)
        model.collapseSidebar()
        searchText = ""
    }
}
