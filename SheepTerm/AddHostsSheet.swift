import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Many hosts at once: a table you paste a spreadsheet into (View → Add
/// Hosts…, the sidebar button, or a group's context menu).
///
/// The parsing rules live in `BulkHostParser` (Models.swift) so they can be
/// tested without a window; this file is the table, the pickers, and the one
/// write into the store. That write is `applyImport(.merge)` — the same door
/// a `.sheepterm` import goes through — so a paste can never overwrite a host
/// that is already there, however it was typed.
struct AddHostsSheet: View {
    let request: AddHostsRequest

    @EnvironmentObject var model: AppModel
    /// Observed explicitly: `credentials` is @Published on CredentialStore,
    /// not on AppModel, so observing `model` alone never redraws these
    /// pickers. Same reason as HostEditSheet.
    @ObservedObject private var credentialStore = AppModel.shared.credentialStore
    /// The groups, for the same reason: another window or Sync can change
    /// them — or delete the one this batch goes to — while the sheet is open.
    @ObservedObject private var store = AppModel.shared.store
    @Environment(\.dismiss) private var dismiss

    @State private var rows: [DraftHost]
    /// Which cell has the keyboard. The grid is hand-built precisely so this
    /// works: SwiftUI's `Table` would not let a cell's TextField take focus at
    /// all (a click selected the row and the keystrokes went nowhere), and
    /// typing a list of hosts by hand is half of what this sheet is for.
    @FocusState private var focus: Field?
    /// The row the keyboard was last in — kept after focus is lost, because
    /// clicking "−" or a Paste item takes it away and "the row you are in" is
    /// exactly what those two need to know.
    @State private var activeRowID: UUID?
    /// The examples popover beside Import… (6.1 (9)).
    @State private var showExamples = false
    /// The cell the keyboard is on its way to: its row is scrolled into view
    /// first. nil once it is there, so asking for the same cell again works.
    @State private var heading: Field?
    @State private var onScreen = OnScreen()
    @State private var away = Away()
    @State private var host = HostWindow()
    @State private var groupChoice: GroupChoice
    @State private var newGroupName = ""
    /// Applies to every row that leaves its Credential cell empty — never to
    /// one whose pasted credential text matched nothing (see
    /// `BulkHostParser.credentialChoice`).
    @State private var defaultCredentialID: UUID?
    /// What the last paste did. Plain text under the table: a paste that
    /// lands 40 rows off the bottom of the view is otherwise indistinguishable
    /// from one that landed nothing.
    @State private var status: String?
    /// One box for the whole batch (no CSV column): every host added/imported
    /// here gets `Host.noLog`.
    @State private var noLog = false
    /// The row under the pointer: its × shows (6.1 (17)).
    @State private var hoveredRowID: UUID?
    @State private var planner = Planner()
    /// Which group the hosts land in. An enum rather than `UUID?`, because
    /// nil would have to mean both "create a new one" and "nothing picked".
    private enum GroupChoice: Hashable {
        case existing(UUID)
        case new
    }

    /// One editable cell. All three are text, so Tab walks them in order and
    /// Return means the same thing in each.
    private enum Field: Hashable {
        case name(UUID)
        case address(UUID)
        case credential(UUID)
        case section(UUID)

        /// As Tab goes through them.
        static let columns: [(UUID) -> Field] = [Field.name, Field.address, Field.credential, Field.section]

        var rowID: UUID {
            switch self {
            case .name(let id), .address(let id), .credential(let id), .section(let id):
                return id
            }
        }
    }

    /// The part of the grid that can be seen. Nothing is drawn from it.
    private final class OnScreen { var range: ClosedRange<CGFloat> = 0...0 }

    /// The cell in use when its row was scrolled out of sight: the row is gone
    /// then, and nothing in the window has the keyboard.
    private final class Away {
        var cell: Field?
        /// What was selected in it: a field that gets the keyboard selects all
        /// its text, and the next letter would replace it.
        var selection: NSRange?
        /// Just given back, for the key on its way: `focus` says so later.
        var back: Field?
        var monitor: Any?
    }

    /// One row of the grid. The Credential cell is TEXT, with three meanings
    /// resolved when Add is pressed (and shown live in the cell's caption):
    /// blank = the sheet's default credential, the name or username of a saved
    /// credential = that credential, anything else = this row's username with
    /// no credential at all. Never a password — nothing in this sheet takes
    /// one.
    struct DraftHost: Identifiable, Hashable {
        let id = UUID()
        var name = ""
        var address = ""
        var credentialText = ""
        /// This host's sub-heading inside the chosen group. Blank = loose in
        /// the group. Per ROW — two rows of one paste can name two
        /// headings — and a name that does not exist yet creates it.
        var sectionText = ""
        /// SSH, Jump, Telnet, Serial or Web (6.0 (28)) — the Type cell's menu,
        /// or a Type field of a paste / CSV.
        var type: HostType = .ssh
        /// The credential chosen from the cell's MENU, by id. Names are not
        /// unique, so the text alone cannot say which "core" was meant; the
        /// pick can.
        ///
        /// Cleared in ONE case only: a BLOCK paste (a tab or a second line)
        /// that WRITES this row's Credential cell (`spreadIfPasted`'s loop) —
        /// never merely because a paste started in the cell. Otherwise it
        /// is governed by the resolver's rule alone: it counts exactly while
        /// the cell holds that credential's name
        /// (`BulkHostParser.resolveCredential(_:picked:in:)`). Clearing it on
        /// every keystroke lost it on the way through intermediate text — type
        /// "x" and delete it, or ⌘X ⌘V, or ⌘Z, and the cell read "core" again
        /// with the pick gone, saving the host with the OTHER "core".
        var pickedCredentialID: UUID?

        /// Nothing typed or pasted into it yet — the rows a paste fills first.
        var isBlank: Bool {
            // The Type cell alone is not content: a row with only a type has
            // nothing to add, so a paste may still fill it (Fable).
            name.isEmpty && address.isEmpty && credentialText.isEmpty && sectionText.isEmpty
        }
    }

    /// Enough empty rows to look like a table you can type in, rather than an
    /// empty box that only accepts a paste.
    private static let initialRows = 4
    /// Far past any real host list, and still a grid that opens.
    private static let importRowCap = 2_000

    init(request: AddHostsRequest) {
        self.request = request
        _rows = State(initialValue: (0..<Self.initialRows).map { _ in DraftHost() })
        let groups = AppModel.shared.store.groups
        // Opened from a group's context menu: that group, unless it has gone.
        if let wanted = request.groupID, groups.contains(where: { $0.id == wanted }) {
            _groupChoice = State(initialValue: .existing(wanted))
        } else if let first = groups.first {
            _groupChoice = State(initialValue: .existing(first.id))
        } else {
            _groupChoice = State(initialValue: .new)
        }
    }

    var body: some View {
        let plan = plan
        return VStack(alignment: .leading, spacing: 0) {
            bar(plan)
            HStack(alignment: .top, spacing: 8) {
            VStack(spacing: 0) {
                header(plan)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            // By id, never by index: `$rows[index]` for a row
                            // that removes itself points past the end of the
                            // array for one render, which is a crash.
                            // The row NUMBER for the accessibility labels,
                            // worked out ONCE per render: asking
                            // `firstIndex(of:)` inside each row would be a
                            // scan per row on a 2,000-row grid.
                            let numbers = rowNumbers
                            ForEach($rows) { $row in
                                gridRow($row, number: numbers[row.id] ?? 0, plan: plan)
                                    .id(row.id)
                            }
                        }
                    }
                    // No animation: the next key may already be waiting,
                    // and only a row that is there takes the keyboard.
                    .onChange(of: heading) { _, cell in
                        if let cell { proxy.scrollTo(cell.rowID) }
                    }
                    .onScrollGeometryChange(for: ClosedRange<CGFloat>.self) { $0.visibleRect.minY...max($0.visibleRect.minY, $0.visibleRect.maxY) } action: { _, now in
                        if let editor = host.window?.firstResponder as? NSTextView { away.selection = editor.selectedRange() }
                        onScreen.range = now
                        arrive()
                    }
                    .onKeyPress(phases: [.down, .repeat]) { tab($0) { proxy.scrollTo($0) } }
                }
            }
            .padding(.bottom, 4)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            // A file dropped anywhere the text fields do not already claim
            // (the header, the empty area under the rows) reads the same way
            // Import CSV… does. A drop that lands ON a field is the field's —
            // AppKit gets there first and there is no fighting it.
            .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                guard let provider = providers.first else { return false }
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    DispatchQueue.main.async { importFile(at: url) }
                }
                return true
            }
            .onChange(of: focus) { left, moved in
                // Remembered, not read back from `focus`: clicking "−" or a
                // Paste item clears focus, and that is exactly when those two
                // need to know which row the user was in.
                if let moved { activeRowID = moved.rowID }
                if moved == nil, let left { scrolledAway(left) } else { forgetAway() }
            }
            .onDisappear { forgetAway() }
            .background { Self.card.fill(Theme.termBackground) }
            .clipShape(Self.card)
            .overlay { Self.card.strokeBorder(Theme.ink.opacity(0.14), lineWidth: PaneVeil.D3.border) }
            // The card is the terminal's colour, which can be dark in a light
            // app: what is on it follows the card.
            .environment(\.colorScheme, Theme.currentTerminalTheme.isLight ? .light : .dark)
            // Where every row lands, beside the grid and as it is typed (the
            // owner, 2026-12-24: one screen, "จะได้แก้ง่าย"; it was a second step).
            previewPanel(plan.top).frame(width: Self.previewWidth)
            }
            .padding(.init(top: 2, leading: 8, bottom: note == nil ? 8 : 5, trailing: 8))

            // Only when there is something to say.
            if let note {
                Text(note)
                    .font(.system(size: 11))
                    .foregroundStyle(newGroupNameTaken ? Theme.destructive : Theme.dimText)
                    .lineLimit(2)
                    .padding(.init(top: 0, leading: 12, bottom: 7, trailing: 12))
            }
        }
        .resizableSheet(min: CGSize(width: 760, height: 200), ideal: CGSize(width: 780, height: 320))
        .onChange(of: chosenGroup?.name) { name, now in
            if now == nil, case .existing = groupChoice { groupGone(named: name) }
        }
        .background { HostWindowReader(host: host) }
        .sheepSheetChrome()
        .noAutoFill()
        // ⌘V while NO cell holds the keyboard. Right after the sheet opens the
        // focus ring is drawn before the field is actually first responder
        // (measured with a real ⌘V at 1.5 s and 3 s: nothing landed until the
        // cell was clicked), and a paste that goes nowhere looks broken. The
        // paste command falls through to the view when no field editor takes
        // it, and lands here as a block from the first blank row — the same
        // path Import CSV… uses. A cell that HAS the keyboard never gets here:
        // its field editor handles ⌘V first, and `spreadIfPasted` spreads it.
        .onPasteCommand(of: [.plainText]) { _ in
            guard let text = NSPasteboard.general.string(forType: .string) else { return }
            pasteBlock(text)
        }
        .task {
            if let text = request.debugPaste { pasteBlock(text); return }
            if let url = request.debugImport { importFile(at: url); return }
            // Import ▸ Hosts File… (6.0 (57)): the panel over the sheet, once it is up.
            if request.importFile {
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
                importFromFile()
                return
            }
            // Straight into the first cell — unless there is no group yet, in
            // which case the group's name has to be typed first.
            //
            // In `onAppear` this did nothing: the assignment lands before the
            // sheet has a window to own the first responder, so the field
            // never took focus and a ⌘V right after opening went NOWHERE —
            // measured twice, at 1.5 s and at 4 s after the sheet appeared,
            // with no focus ring on screen either. A turn later (and after
            // the first layout) it sticks.
            guard groupChoice != .new, let first = rows.first else { return }
            try? await Task.sleep(for: .milliseconds(80))
            // The sheet can be gone by now (opened and closed inside 80 ms,
            // or dismissed by Escape): focusing a field on a view that is
            // being torn down is not something to ask AppKit for.
            guard !Task.isCancelled else { return }
            focus = .name(first.id)
        }
    }

    // MARK: Bar

    private static let card = RoundedRectangle(cornerRadius: PaneVeil.D3.cornerRadius, style: .continuous)

    /// The line under the grid: what is wrong with the group's name, else
    /// what the last paste or import did.
    private var note: String? {
        if groupChoice == .new, newGroupNameTaken { return String(localized: "The name “\(trimmedNewGroupName)” is already used.") }
        return status
    }

    /// One thin row, as Broadcast and Snippets have: where the hosts go on
    /// the left, what can be done on the right.
    private func bar(_ plan: Plan) -> some View {
        HStack(spacing: 2) {
            SheetBarButton(symbol: "xmark", name: "Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Text("Add Hosts")
                .fontWeight(.semibold)
                .padding(.horizontal, 4)
                .help("Type into the grid (Tab moves on, Return adds a row), ⌘V a block from a spreadsheet into a cell — it spreads out from there — or Import… (CSV, JSON or an OpenSSH config). A header row must use these names: Name, Host / IP, Credential, Group. A host may be written admin@host:2222.")
            destination
            Spacer(minLength: 4)
            Button {
                importFromFile()
            } label: {
                Label("Import…", systemImage: "square.and.arrow.down").labelStyle(.iconOnly).font(.system(size: 11))
            }
            .buttonStyle(ChromeIconButtonStyle(width: 22, height: 18))
            .help("CSV, JSON, an OpenSSH config, or sessions from PuTTY, SecureCRT or MobaXterm — the rows land here to look over before Add")
            // What each type and each file looks like (6.1 (9), the owner: tips with an example per type).
            SheetBarButton(symbol: "questionmark.circle", name: "Examples: each type, and each file Import… reads") { showExamples = true }
            .popover(isPresented: $showExamples, arrowEdge: .bottom) { ImportExamples() }
            SheetBarButton(symbol: "plus", name: "Add an empty row (or press Return in the last one)") { addRow() }
            SheetBarButton(symbol: "text.badge.xmark", name: "Don't Log", lit: noLog,
                           help: "Hosts added here never write a session log, even with Log Sessions to File on.") { noLog.toggle() }
                .accessibilityAddTraits(noLog ? .isSelected : [])
                .padding(.trailing, 4)
            // ⌘Return, not Return: Return in a cell is the next row, and this saves.
            Button("Add \(plan.adding) Hosts") { add() }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(plan.adding == 0 || !groupIsValid)
        }
        .controlSize(.small)
        .sheetBar()
    }

    /// Which group, and which credential for the rows that name none.
    @ViewBuilder private var destination: some View {
        groupMenu
        if groupChoice == .new {
            TextField("New group name", text: $newGroupName, prompt: Text("New group name").foregroundStyle(Theme.dimText))
                .textFieldStyle(.plain)
                .foregroundStyle(newGroupNameTaken ? Theme.destructive : Theme.tabText)
                .padding(.horizontal, 6)
                .frame(width: 130, height: 18)
                .background(Theme.ink.opacity(0.08), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .onKeyPress(phases: [.down, .repeat]) { tabIntoGrid($0) }
        }
        credentialMenu
    }

    private var groupMenu: some View {
        Menu {
            Picker("Group", selection: $groupChoice) {
                // Every group as its path, in sidebar order: two subgroups
                // may share a name ("Floor 2" in two buildings).
                let index = store.groupIndex
                ForEach(GroupTree.preorder(index), id: \.group.id) { entry in
                    Text(GroupTree.shownPath(of: entry.group.id, in: index))
                        .tag(GroupChoice.existing(entry.group.id))
                }
                Divider()
                Text("Create New Group…").tag(GroupChoice.new)
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            if case .existing(let id) = groupChoice {
                Label(Self.short(GroupTree.shownPath(of: id, in: store.groupIndex)), systemImage: "folder").labelStyle(.titleAndIcon)
            } else {
                Label("New Group", systemImage: "folder.badge.plus").labelStyle(.titleAndIcon)
            }
        }
        .modifier(BarMenu())
        .help("Group")
        .accessibilityLabel("Group")
    }

    private var credentialMenu: some View {
        Menu {
            Picker("Default credential", selection: $defaultCredentialID) {
                Text("None (ask when connecting)").tag(UUID?.none)
                ForEach(credentialStore.credentials) { credential in
                    Text(credential.menuLabel)
                        .tag(UUID?.some(credential.id))
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            if let id = defaultCredentialID, let picked = credentialStore.credential(for: id) {
                Label(Self.short(picked.name), systemImage: "key").labelStyle(.titleAndIcon)
            } else {
                Label("Default credential", systemImage: "key").labelStyle(.iconOnly)
            }
        }
        .modifier(BarMenu())
        .help("Used by every row that leaves its Credential cell empty. A cell holding text that names no saved credential is that host's username instead — it does not fall back to this. Only the reference is saved — passwords stay in the Keychain.")
        .accessibilityLabel("Default credential")
    }

    /// A menu's text is as wide as it is; a long path keeps its two ends.
    static func short(_ name: String, limit: Int = 26) -> String {
        name.count <= limit ? name : name.prefix(limit / 2 - 1) + "…" + name.suffix(limit / 2)
    }

    /// A menu in the bar: its text and a small arrow, no box.
    private struct BarMenu: ViewModifier {
        func body(content: Content) -> some View {
            content
                .menuStyle(.borderlessButton)
                .menuIndicator(.visible)
                .foregroundStyle(Theme.dimText)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 4)
        }
    }

    // MARK: Grid

    /// Name is as wide as its longest text, Host / IP takes the slack — and
    /// Name stops growing where Host / IP would go below its minimum: a long
    /// name made the grid wider than the sheet, with Cancel off its edge.
    /// Credential and Subgroup are fixed, because a picker list beside a
    /// growing field reads badly.
    private static let nameMinWidth: CGFloat = 100

    /// A column for these texts, so what follows it starts beside the longest
    /// one. The longest by letters is the one measured: a grid may hold 2,000
    /// rows and this runs on every edit.
    static func fitted(_ texts: [String], min lowest: CGFloat, max highest: CGFloat = 240, gap: CGFloat) -> CGFloat {
        guard let longest = texts.max(by: { $0.count < $1.count }) else { return lowest }
        let width = (longest as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12)]).width
        return Swift.min(highest, Swift.max(lowest, (width + gap).rounded(.up)))
    }

    private static let addressMinWidth: CGFloat = 130
    private static let fixedFieldWidth: CGFloat = 84
    private static let chevronWidth: CGFloat = 14
    private static let chevronGap: CGFloat = 4
    /// Field + gap + chevron: the width of a whole fixed column, and what the
    /// header label above it is given, so the two line up to the pixel.
    private static let fixedColumnWidth = fixedFieldWidth + chevronGap + chevronWidth
    private static let trailingWidth: CGFloat = 24
    private static let columnGap: CGFloat = 4
    private static let rowHeight: CGFloat = 25

    /// ONE layout for the header and for every row. A label cannot drift off
    /// its field if both are placed by the same function — which is exactly
    /// what had happened to "Section".
    private static let typeWidth: CGFloat = 46

    private func gridLine<T: View, A: View, B: View, C: View, D: View, E: View>(
        nameWidth: CGFloat,
        @ViewBuilder type: () -> T,
        @ViewBuilder name: () -> A,
        @ViewBuilder address: () -> B,
        @ViewBuilder credential: () -> C,
        @ViewBuilder section: () -> D,
        @ViewBuilder trailing: () -> E
    ) -> some View {
        HStack(spacing: Self.columnGap) {
            type()
                .frame(width: Self.typeWidth, alignment: .leading)
            Self.line.frame(width: 1)
            // As wide as the longest name, so its address is beside it.
            name()
                .frame(minWidth: Self.nameMinWidth, maxWidth: nameWidth, alignment: .leading)
                .layoutPriority(1)
            Self.line.frame(width: 1)
            // The one flexible column: it takes the slack.
            address()
                .frame(minWidth: Self.addressMinWidth, maxWidth: .infinity, alignment: .leading)
            Self.line.frame(width: 1)
            credential()
                .frame(width: Self.fixedColumnWidth, alignment: .leading)
            Self.line.frame(width: 1)
            section()
                .frame(width: Self.fixedColumnWidth, alignment: .leading)
            // No Spacer anywhere: the ✕ sits against the right edge of the
            // grid at any width.
            trailing()
                .frame(width: Self.trailingWidth, alignment: .center)
        }
        .padding(.horizontal, 8)
        .frame(height: Self.rowHeight)
        .overlay(alignment: .bottom) { Self.line.frame(height: 1) }
    }

    /// The table's lines: faint (the owner, 2026-12-24: "มีเส้นตารางจางๆได้").
    private static var line: some View { Rectangle().fill(Theme.ink.opacity(0.07)) }

    private func header(_ plan: Plan) -> some View {
        gridLine(nameWidth: plan.nameWidth) {
            Text("Type").help("SSH, Server, Docker, Cloud, Jump, Telnet, Web, RDP or VNC — a CSV or paste may carry a Type column")
        } name: {
            Text("Name").padding(.leading, GridCell.inset)
        } address: {
            Text("Host / IP").padding(.leading, GridCell.inset)
        } credential: {
            Text("Credential").padding(.leading, GridCell.inset).help(Self.credentialRules)
        } section: {
            Text("Subgroup").padding(.leading, GridCell.inset).help(Self.sectionRules)
        } trailing: {
            // A bare `Color.clear` is flexible in BOTH axes and stretched the
            // header band to fill the grid — it needs a size of its own.
            Color.clear.frame(width: 1, height: 1)
        }
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(Theme.dimText)
    }

    /// A fixed column: its field, then its list. The chevron's space is kept
    /// even when there is no list to show, so the fields of every row stay on
    /// the same two verticals whether or not anything is saved yet.
    /// One entry of a fixed column's menu. The id is what `ForEach` keys on
    /// and what `pick` receives — for a credential that is its UUID, because
    /// two credentials can share a name AND a username, and keying the menu on
    /// its label made the second of such a pair unreachable.
    struct MenuEntry: Identifiable, Hashable {
        let id: String
        let label: String
    }

    private func fixedCell<Field: View>(menu: [MenuEntry],
                                        menuLabel: LocalizedStringKey,
                                        help: LocalizedStringKey,
                                        pick: @escaping (MenuEntry) -> Void,
                                        @ViewBuilder field: () -> Field) -> some View {
        HStack(spacing: Self.chevronGap) {
            field()
                .frame(width: Self.fixedFieldWidth)
            Group {
                if menu.isEmpty {
                    // Keeps the column's width, shows nothing: an empty menu
                    // would be a dead arrow. Sized, for the same reason the
                    // header's placeholder is.
                    Color.clear.frame(width: 1, height: 1)
                } else {
                    Menu {
                        ForEach(menu) { entry in
                            Button(entry.label) { pick(entry) }
                        }
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .foregroundStyle(.secondary)
                    .help(help)
                    // A chevron on its own reads as "menu" and there are two
                    // of them in every row.
                    .accessibilityLabel(menuLabel)
                }
            }
            .frame(width: Self.chevronWidth)
        }
    }

    // MARK: Preview (6.1 (17))

    /// What the grid comes to as it stands: every row as the host it makes and
    /// where that lands. The preview, the marks in the grid, the number on the
    /// button and Add all read this one answer (6.2 (31)).
    private struct Plan {
        let top: AddHostsPreview.Node
        let warnings: [UUID: AddHostsPreview.Warning]
        var adding: Int { top.count }
        /// As wide as the longest name.
        let nameWidth: CGFloat
        /// The two cell menus, the same for every row.
        let credentialMenu: [MenuEntry]
        let subgroupMenu: [MenuEntry]
    }

    /// Keeps the last plan while nothing it reads has changed: the pointer
    /// crossing the rows and the keyboard moving between cells draw the sheet
    /// again, and 2,000 rows are not filed again for that.
    private final class Planner {
        struct Inputs: Equatable {
            var rows: [DraftHost]
            var root: UUID?
            var newName: String
            var defaultCredentialID: UUID?
            var credentials: [Credential]
            var revision: Int
        }
        private var last: (inputs: Inputs, plan: Plan)?
        func plan(_ inputs: Inputs, make: () -> Plan) -> Plan {
            if let last, last.inputs == inputs { return last.plan }
            let plan = make()
            last = (inputs, plan)
            return plan
        }

        /// What every row's login is read from, beside the row itself.
        struct Logins: Equatable {
            var credentials: [Credential]
            var chosen: UUID?
        }
        let memo = AddHostsPreview.RowMemo<DraftHost, Logins>()

        private var lastLookup: (credentials: [Credential], lookup: BulkHostParser.CredentialLookup)?
        func lookup(_ credentials: [Credential], triples: () -> [(id: UUID, name: String, username: String)]) -> BulkHostParser.CredentialLookup {
            if let lastLookup, lastLookup.credentials == credentials { return lastLookup.lookup }
            let made = BulkHostParser.CredentialLookup(triples())
            lastLookup = (credentials, made)
            return made
        }
    }

    private var plan: Plan {
        planner.plan(.init(rows: rows, root: chosenGroup?.id, newName: trimmedNewGroupName, defaultCredentialID: defaultCredentialID,
                           credentials: credentialStore.credentials, revision: store.revision)) {
            let top = tree(of: planner.memo.rows(rows, context: .init(credentials: credentialStore.credentials, chosen: defaultCredentialID)) { hostRows($0) })
            return Plan(top: top, warnings: top.warnings,
                        nameWidth: Self.fitted(rows.map(\.name), min: Self.nameMinWidth, gap: 2 * GridCell.inset + 6),
                        credentialMenu: BulkHostParser.credentialMenuLabels(credentialTriples)
                            .map { MenuEntry(id: $0.id.uuidString, label: $0.label) },
                        subgroupMenu: sectionsInChosenGroup.map { MenuEntry(id: $0, label: $0) })
        }
    }

    /// The rows with an address, each as the host Add makes of it.
    private func hostRows(_ rows: [DraftHost]) -> [AddHostsPreview.Row] {
        let lookup = credentialLookup
        return AddHostsPreview.rows(rows.map { row in
            let (chosen, typedUsername) = resolved(row, in: lookup)
            return .init(id: row.id, name: row.name, address: row.address, section: row.sectionText, type: row.type,
                         credentialID: chosen?.id, credentialUsername: chosen?.username, typedUsername: typedUsername)
        }, noLog: noLog)
    }

    private func tree(of rows: [AddHostsPreview.Row]) -> AddHostsPreview.Node {
        AddHostsPreview.tree(rows: rows, root: chosenGroup?.id,
                             newName: trimmedNewGroupName.isEmpty ? String(localized: "New Group") : trimmedNewGroupName,
                             groups: store.groups)
    }

    /// The group the batch goes to while it is there; nil = a new one.
    private var chosenGroup: HostGroup? {
        guard case .existing(let id) = groupChoice else { return nil }
        return store.groupIndex.positions[id].map { store.groups[$0] }
    }

    /// The group was deleted under the sheet (another window, Sync): the rows
    /// stay, and unless another group is picked they go into a new one of the
    /// name it had.
    private func groupGone(named name: String?) {
        newGroupName = name ?? ""
        groupChoice = .new
        status = String(localized: "That group no longer exists.")
    }

    private static let previewWidth: CGFloat = 168

    /// Flat beside the grid, as Broadcast's tabs are. A host clicked here puts
    /// the keyboard in its row.
    private func previewPanel(_ top: AddHostsPreview.Node) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                AddHostsPreviewNode(node: top, all: top.flattened, active: activeRowID, move: moveRow,
                                    select: { id in activeRowID = id; go(to: .name(id)) })
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 3)
        }
    }

    /// A drop or Move to ▸ in the preview: the row's Subgroup cell becomes
    /// that node's path — the grid stays the one thing Add saves.
    private func moveRow(_ id: UUID, to path: String) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        rows[index].sectionText = path
    }

    /// id → 1-based row number, for the accessibility labels. A cell that
    /// reads as just "Name" is useless in a grid of forty of them.
    private var rowNumbers: [UUID: Int] {
        var map: [UUID: Int] = [:]
        for (offset, row) in rows.enumerated() { map[row.id] = offset + 1 }
        return map
    }

    private func gridRow(_ row: Binding<DraftHost>, number: Int, plan: Plan) -> some View {
        let id = row.wrappedValue.id
        let meaning = meaning(of: row.wrappedValue)
        let reason = AddHostsPreviewNode.reason(plan.warnings[id])
        return gridLine(nameWidth: plan.nameWidth) {
            HostTypeMenu(selection: row.type, types: HostType.bulkTypes)
        } name: {
            // No placeholder text in any cell: an example in every empty cell
            // reads as content, and forty of them read as a filled table.
            TextField("", text: row.name)
                .accessibilityLabel("Name, row \(number)")
                .focused($focus, equals: .name(id))
                .textFieldStyle(.plain)
                .modifier(GridCell(focused: focus == .name(id)))
                .onSubmit { submit(from: id) }
                .onChange(of: row.wrappedValue.name) { previous, typed in
                    spreadIfPasted(typed, previous: previous, anchorRow: id, column: .name)
                }
        } address: {
            TextField("", text: row.address)
                .accessibilityLabel("Host / IP, row \(number)")
                .focused($focus, equals: .address(id))
                .textFieldStyle(.plain)
                .modifier(GridCell(focused: focus == .address(id)))
                .onSubmit { submit(from: id) }
                .onChange(of: row.wrappedValue.address) { previous, typed in
                    spreadIfPasted(typed, previous: previous, anchorRow: id, column: .address)
                }
                // Orange when the `user@` here is the login this row will
                // use — i.e. the Default credential above does NOT apply to
                // it. Same colour, same meaning as the Credential cell's:
                // "this row asks for a password".
                .foregroundStyle(addressWarning(row.wrappedValue) == nil
                                 ? AnyShapeStyle(.primary) : AnyShapeStyle(.orange))
                .help(addressWarning(row.wrappedValue)
                      ?? String(localized: "10.0.0.1, admin@host:2222 — a port and a user may be written here."))
        } credential: {
            fixedCell(menu: plan.credentialMenu,
                      menuLabel: "Credential list",
                      help: "Pick a saved credential — it writes its name into the cell",
                      pick: { entry in
                          // By ID: the menu shows "name (username)" and the
                          // cell holds only the NAME, which two credentials
                          // can share — so the pick is remembered beside it.
                          guard let uuid = UUID(uuidString: entry.id),
                                let picked = credentialStore.credential(for: uuid) else { return }
                          // CLEANED, defensively: names are cleaned on the way
                          // into the store now, but a credentials.json from an
                          // older build (or a hand edit) can carry a tab or a
                          // newline, and writing that into a cell reads as a
                          // block paste and spreads into the next column. The
                          // resolver compares the cleaned name too, so the
                          // pick still holds for such a name.
                          row.credentialText.wrappedValue = ConfigurationHygiene.cleanedName(picked.name)
                          row.pickedCredentialID.wrappedValue = picked.id
                      }) {
                TextField("", text: row.credentialText)
                    .accessibilityLabel("Credential, row \(number)")
                    .focused($focus, equals: .credential(id))
                .textFieldStyle(.plain)
                .modifier(GridCell(focused: focus == .credential(id)))
                    .onSubmit { submit(from: id) }
                    .onChange(of: row.wrappedValue.credentialText) { previous, typed in
                        // No clearing of the pick here: the resolver already
                        // ignores a pick whose name is not the text, so a
                        // kept pick can never describe different text — and
                        // clearing it lost it through intermediate edits.
                        spreadIfPasted(typed, previous: previous, anchorRow: id, column: .credential)
                    }
                    // What the text MEANS, without a column of its own: the
                    // caption needed ~52 pt that the grid does not have to
                    // spare, and the field can say it itself. Orange = "this
                    // is a username, not one of your credentials", which is
                    // the one outcome a user cannot see for themselves; the
                    // tooltip spells all three out.
                    .foregroundStyle(meaning == "username" ? AnyShapeStyle(.orange) : AnyShapeStyle(.primary))
                    .help(meaning.map { "\(Self.meaningLabel($0)) — \(Self.credentialRules)" } ?? Self.credentialRules)
            }
        } section: {
            fixedCell(menu: plan.subgroupMenu,
                      menuLabel: "Subgroup list",
                      help: "Pick a subgroup you already have",
                      pick: { row.sectionText.wrappedValue = $0.label }) {
                TextField("", text: row.sectionText)
                    .accessibilityLabel("Subgroup, row \(number)")
                    .focused($focus, equals: .section(id))
                .textFieldStyle(.plain)
                .modifier(GridCell(focused: focus == .section(id)))
                    .onSubmit { submit(from: id) }
                    .onChange(of: row.wrappedValue.sectionText) { previous, typed in
                        // A BLOCK goes to the spread WHOLE — `write` caps each
                        // value it lands. Capping here first truncated the
                        // block itself and lost its last rows. One long value
                        // is shortened in place, so the cell cannot show one
                        // spelling and file another. The rule is
                        // `BulkHostParser.sectionCellEdit`, where it is tested.
                        switch BulkHostParser.sectionCellEdit(typed) {
                        case .spread:
                            spreadIfPasted(typed, previous: previous, anchorRow: id, column: .section)
                        case .cap(let cleaned):
                            row.sectionText.wrappedValue = cleaned
                        case .keep:
                            break
                        }
                    }
                    .help(Self.sectionRules)
            }
        } trailing: {
            // The row's state (6.1 (17)): a warning the preview found; under
            // the pointer, × instead (clean UI: no column of buttons on every
            // row), which says the warning too — whoever goes there to read
            // it finds the × in its place. Always a view of its own size: an
            // empty `if` collapsed the column and shifted the row's cells.
            ZStack {
            Color.clear.frame(width: 1, height: 1)
            if hoveredRowID == id {
                Button {
                    remove(id)
                } label: {
                    Image(systemName: "xmark.circle")
                }
                .buttonStyle(.plain)
                .foregroundStyle(reason == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(Theme.warn))
                .help([reason, String(localized: "Remove this row")].compactMap { $0 }.joined(separator: "\n"))
                .accessibilityLabel("Remove row \(number)")
            } else if let reason {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.warn)
                    .accessibilityLabel(reason)
            }
            }
        }
        .background(Theme.ink.opacity(hoveredRowID == id ? 0.04 : 0))
        .onHover { inside in
            if inside { hoveredRowID = id } else if hoveredRowID == id { hoveredRowID = nil }
        }
    }

    /// Return: on to the next row, and off the end it makes one — the same
    /// thing the "+" button does, where the hands already are.
    private func submit(from id: UUID) {
        // A second Return can come before the first one's row has the keyboard.
        guard let index = rows.firstIndex(where: { $0.id == heading?.rowID }) ?? rows.firstIndex(where: { $0.id == id }) else { return }
        if index == rows.count - 1 {
            addRow()
        } else {
            go(to: .name(rows[index + 1].id))
        }
    }

    /// The keyboard to a cell. A row that is not on screen refuses it, so
    /// `heading` scrolls that one in first.
    private func go(to cell: Field) {
        heading = cell
        arrive()
    }

    private func arrive() {
        // A cell scrolled back takes the keyboard only while nothing else has it.
        let free = host.window.map { $0.firstResponder === $0 } ?? false
        guard let cell = heading ?? (free ? away.cell : nil), let index = rows.firstIndex(where: { $0.id == cell.rowID }),
              BulkHostParser.rowIsSeen(index, height: Self.rowHeight, in: onScreen.range) else { return }
        heading = nil
        // Off this update: the keyboard is AppKit's to give.
        if free, cell == away.cell { DispatchQueue.main.async { handBack() }; return }
        // A field outside the grid (the new group's name) has to let go, or a
        // row that was just scrolled in never gets the keyboard.
        if focus == nil { host.window?.makeFirstResponder(nil) }
        focus = cell
    }

    /// The keyboard went with its row: the cell is remembered until it has it
    /// again (its row is scrolled back, or something is typed) or the user
    /// goes elsewhere.
    private func scrolledAway(_ cell: Field) {
        guard heading == nil, let index = rows.firstIndex(where: { $0.id == cell.rowID }),
              !BulkHostParser.rowIsSeen(index, height: Self.rowHeight, in: onScreen.range) else { return }
        away.cell = cell
        guard away.monitor == nil else { return }
        // It looks on: every event but Tab goes where it was going.
        away.monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown]) { event in
            MainActor.assumeIsolated { bringBack(for: event) } ? nil : event
        }
    }

    private func forgetAway() {
        if let monitor = away.monitor { NSEvent.removeMonitor(monitor) }
        (away.monitor, away.cell, away.selection, away.back) = (nil, nil, nil, nil)
    }

    /// Something is typed while the cell is out of sight: its row comes in and
    /// it gets the keyboard now, before the key that is on its way is sent.
    /// true: a Tab, which has gone on from the cell already.
    private func bringBack(for event: NSEvent) -> Bool {
        // SwiftUI keeps a closed sheet's views for a while, `onDisappear` with them.
        guard let window = host.window, window.isVisible else { forgetAway(); return false }
        guard event.window === window else { return false }
        guard event.type == .keyDown else {
            // A click is the user going elsewhere, unless it is on the scroll bar.
            if !(window.contentView?.superview?.hitTest(event.locationInWindow) is NSScroller) { forgetAway() }
            return false
        }
        guard let cell = away.cell, rows.contains(where: { $0.id == cell.rowID }), window.firstResponder === window else { forgetAway(); return false }
        let flags = event.modifierFlags, characters = event.characters ?? ""
        guard AddHostsPreview.typesInCell(characters, command: flags.contains(.command), control: flags.contains(.control)) else { return false }
        // With Keyboard Navigation Tab goes on from the cell itself, as on screen.
        if !NSApp.isFullKeyboardAccessEnabled, ["\t", "\u{19}"].contains(characters), !flags.contains(.option), let next = cellAfter(cell, back: characters != "\t") {
            forgetAway()
            go(to: next)
            return true
        }
        go(to: cell)
        window.contentView?.layoutSubtreeIfNeeded()
        handBack()
        away.back = cell
        return false
    }

    /// The keyboard to the cell that lost it, now its row is there. By AppKit:
    /// `focus` moves later, after the next key, and selects all there is.
    private func handBack() {
        guard let window = host.window, window.firstResponder === window, let cell = away.cell,
              let index = rows.firstIndex(where: { $0.id == cell.rowID }), BulkHostParser.rowIsSeen(index, height: Self.rowHeight, in: onScreen.range),
              let column = Field.columns.firstIndex(where: { $0(cell.rowID) == cell }),
              let field = Self.cells(in: window.contentView, row: index).sorted(by: { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX }).dropFirst(column).first,
              window.makeFirstResponder(field), let editor = window.firstResponder as? NSTextView else { return }
        let end = (editor.string as NSString).length
        editor.setSelectedRange(away.selection.flatMap { NSMaxRange($0) <= end ? $0 : nil } ?? NSRange(location: end, length: 0))
        forgetAway()
    }

    /// The text fields of a row that is on screen. (SwiftUI keeps those of
    /// rows that went, hidden.)
    private static func cells(in view: NSView?, row: Int) -> [NSTextField] {
        guard let view else { return [] }
        if let field = view as? NSTextField, field.isEditable, !field.isHiddenOrHasHiddenAncestor, let grid = field.enclosingScrollView?.documentView {
            return Int(field.convert(NSPoint(x: field.bounds.midX, y: field.bounds.midY), to: grid).y / rowHeight) == row ? [field] : []
        }
        return view.subviews.flatMap { cells(in: $0, row: row) }
    }

    /// Tab or ⇧Tab (true): nil is any other key, or an input method's own Tab.
    private func tabKey(_ press: KeyPress) -> Bool? {
        let back = press.key == "\u{19}" || (press.key == .tab && press.modifiers.contains(.shift))
        guard back || press.key == .tab, press.modifiers.subtracting([.shift, .capsLock]).isEmpty,
              // Tab may be the input method's while it is composing.
              (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true
        else { return nil }
        return back
    }

    /// The cell Tab or ⇧Tab goes on to. With a new group its name is a stop
    /// too, before the first row: nil past the grid's ends.
    private func cellAfter(_ cell: Field, back: Bool) -> Field? {
        guard let index = rows.firstIndex(where: { $0.id == cell.rowID }), let column = Field.columns.firstIndex(where: { $0(cell.rowID) == cell }),
              let next = BulkHostParser.tabStop(row: index, column: column, rows: rows.count, columns: Field.columns.count, back: back, wraps: groupChoice != .new)
        else { return nil }
        return Field.columns[next.column](rows[next.row].id)
    }

    /// Tab and ⇧Tab from cell to cell. AppKit knows only the rows on screen:
    /// it went round inside them, and stuck in one that had just come in.
    private func tab(_ press: KeyPress, bringIn: (UUID) -> Void) -> KeyPress.Result {
        defer { away.back = nil }
        guard let back = tabKey(press), let cell = heading ?? focus ?? away.back else { return .ignored }
        // Keyboard Navigation (System Settings) stops at the menus as well and
        // goes out of the grid: AppKit's order, once the next row is there.
        if NSApp.isFullKeyboardAccessEnabled {
            if let index = rows.firstIndex(where: { $0.id == cell.rowID }).map({ $0 + (back ? -1 : 1) }), rows.indices.contains(index),
               !BulkHostParser.rowIsSeen(index, height: Self.rowHeight, in: onScreen.range) { bringIn(rows[index].id) }
            return .ignored
        }
        guard let next = cellAfter(cell, back: back) else { return .ignored }
        go(to: next)
        return .handled
    }

    /// Tab from the new group's name: the grid's first cell, ⇧Tab its last,
    /// on screen or not.
    private func tabIntoGrid(_ press: KeyPress) -> KeyPress.Result {
        guard !NSApp.isFullKeyboardAccessEnabled, let back = tabKey(press), let row = back ? rows.last : rows.first else { return .ignored }
        go(to: back ? .section(row.id) : .name(row.id))
        return .handled
    }

    private func addRow() {
        let row = DraftHost()
        rows.append(row)
        activeRowID = row.id
        go(to: .name(row.id))
    }

    private func remove(_ id: UUID) {
        rows.removeAll { $0.id == id }
        if activeRowID == id { activeRowID = nil }
        if heading?.rowID == id { heading = nil }
        if away.cell?.rowID == id { forgetAway() }
        // Never leave the grid with nothing to type into.
        if rows.isEmpty { rows = [DraftHost()] }
    }

    // MARK: Validation

    /// What the store would actually WRITE for this field — control
    /// characters out, capped, trimmed. The taken-name warning and the Add
    /// button both hang off this, so the sheet cannot say a name is free that
    /// `addGroup` will then refuse.
    private var trimmedNewGroupName: String {
        HostStore.cleanGroupName(newGroupName)
    }

    /// Case-sensitive equality, the same test `HostStore.addGroup` applies —
    /// it refuses a duplicate name and says nothing, so this sheet has to say
    /// it instead of letting Add look like it was ignored.
    private var newGroupNameTaken: Bool {
        !trimmedNewGroupName.isEmpty
            && store.nameTaken(trimmedNewGroupName, under: nil, except: nil)
    }

    private var groupIsValid: Bool {
        groupChoice != .new || (!trimmedNewGroupName.isEmpty && !newGroupNameTaken)
    }

    // MARK: Paste

    private var credentialTriples: [(id: UUID, name: String, username: String)] {
        credentialStore.credentials.map { ($0.id, $0.name, $0.username) }
    }

    private var credentialLookup: BulkHostParser.CredentialLookup { planner.lookup(credentialStore.credentials) { credentialTriples } }

    private func columnLabel(_ column: BulkHostParser.Column) -> String {
        switch column {
        case .name: return String(localized: "Name")
        case .address: return String(localized: "Host / IP")
        case .credential: return String(localized: "Credential")
        case .section: return String(localized: "Subgroup")
        case .type: return String(localized: "Type")
        }
    }


    private func write(_ value: String, into row: inout DraftHost, column: BulkHostParser.Column) {
        // Every separator out, not just the ends: what makes the paste
        // detection safe is that a value in a cell can never carry one, and
        // this is the single place values are written. A tab in the middle of
        // a pasted field (a quoted TSV cell) would otherwise look like a
        // fresh block paste the next time the row was touched.
        // `storedCellValue` — the ONE definition of what a cell holds, which
        // the status line's filled/cleared counts read too. (Section gets the
        // store's name pass on top; see below.)
        let trimmed = BulkHostParser.storedCellValue(value, column: .name)
        switch column {
        case .name:
            row.name = trimmed
        case .address:
            row.address = trimmed
        case .credential:
            // Stored as typed. Resolving at paste time would have to decide
            // between a credential and a username before the user has seen
            // either, and the cell's caption says which it is anyway.
            row.credentialText = trimmed
            // The pick is NOT cleared here: the resolver decides whether it
            // still describes the text. Clearing it made a single-cell paste
            // of "core\n" behave differently from typing "core".
        case .section:
            // The STORE's pass, not `prefix(64)`: it strips control characters
            // and then caps, and doing it the other way round left the cell
            // one character shorter than the heading the store keeps — two
            // `headingKey`s for one heading, two rows in the sidebar.
            // Re-trimmed after the cap for the same reason `sectionCellEdit`
            // trims its payload: the cap can land on a space, and the store
            // trims one away — the cell has to hold the stored spelling.
            row.sectionText = BulkHostParser.storedCellValue(value, column: .section)
        case .type:
            // A word that is not a type leaves the row as it was (SSH unless
            // picked) — never a guess at what was meant. A BLANK cell too
            // (Fable round 4: "" reads as SSH and reset a Telnet/Jump row).
            if !trimmed.isEmpty, let type = HostType(word: trimmed) { row.type = type }
        }
    }

    /// A pasted row goes into the first blank row before it goes on the end:
    /// the sheet opens with four empty rows, and a paste that skipped them
    /// left the table starting with a hole the user then had to delete.
    @discardableResult
    private func place(_ row: DraftHost) -> Bool {
        if let blank = rows.firstIndex(where: \.isBlank) {
            rows[blank] = row
            return true
        }
        // The grid draws every row it holds; past the cap a paste stops
        // rather than making the sheet unusable.
        guard rows.count < Self.importRowCap else { return false }
        rows.append(row)
        return true
    }

    /// ⌘V with the cursor in a cell, the way a spreadsheet does it: the block
    /// spreads down and to the right from the cell it was pasted into.
    ///
    /// There is no paste EVENT to hook — the field is SwiftUI's — so the VALUE
    /// is the signal. Plain Tab moves focus and Return submits, so a bound
    /// value carrying a tab or a newline arrived by paste — or by a separator
    /// keystroke (⌥Return, ⌥Enter, ⌥Tab, ⌃O, ⌃⌥Return, a ⌃Q-quoted
    /// Tab/Return), which DOES put one in the field. `BulkHostParser.cellPaste`
    /// tells the two apart and such a keystroke is ignored: the cell keeps its
    /// text exactly, untrimmed. Measured in the running app: ⌘V of a
    /// spreadsheet block delivers the whole thing, tabs and newlines included,
    /// into the one cell's binding — which is what makes this work without an
    /// AppKit field of our own. (A local `NSEvent` monitor was tried first and
    /// is the wrong tool: it cannot read `@FocusState` from a closure that
    /// outlives the body, so it never knew which cell to spread from.)
    ///
    /// Re-entrant by nature and safe by the same test: every cell this writes
    /// fires its own `onChange`, and none of those values carries a separator.
    /// `previous` is the cell's text BEFORE the paste (`onChange`'s old
    /// value): the binding already holds the edited text by the time this
    /// runs, so it is the only place the anchor's old value still exists —
    /// the cell gets it back when a block does not write it (or the edit was
    /// a keystroke), and "M cells cleared" counts it when a block writes it
    /// empty.
    private func spreadIfPasted(_ typed: String, previous: String = "", anchorRow: UUID,
                                column: BulkHostParser.Column) {
        guard BulkHostParser.carriesBlockSeparators(typed) else { return }
        guard let anchor = rows.firstIndex(where: { $0.id == anchorRow }) else { return }
        // What the edit WAS — the field's whole value is not the paste. The
        // clipboard is read here only as evidence of what was inserted; the
        // decision is `BulkHostParser.cellPaste`, where it is tested.
        let text: String
        switch BulkHostParser.cellPaste(previous: previous, typed: typed,
                                        clipboard: NSPasteboard.general.string(forType: .string)) {
        case .unchanged(let text):
            // A separator TYPED, not pasted — ⌥Return, ⌥Enter, ⌥Tab, ⌃O,
            // ⌃⌥Return, a ⌃Q-quoted Tab/Return. Read as a paste it was a blank
            // row that cleared the cell (and ⌥Tab the Host beside it); instead
            // the cell gets its text back EXACTLY. Assigned RAW, not through
            // `write`: `write` trims and (for Section) cleans, so "core " +
            // ⌥Return then "sw" became "coresw". Safe raw because `text` is
            // `previous`, the cell's own last value, which never holds a
            // separator (every separator-carrying value comes through here
            // and leaves without one) — so the `onChange` this assignment
            // fires stops at the guard above.
            switch column {
            case .name: rows[anchor].name = text
            case .address: rows[anchor].address = text
            case .credential: rows[anchor].credentialText = text
            case .section: rows[anchor].sectionText = text
            case .type: break
            }
            return
        case .single(let cell):
            // One value — a spreadsheet cell or a line copy, closed by one
            // newline; the comma in "Core, floor 3" is part of the name, not a
            // delimiter. INSERTED where the field put it, like typing it:
            // "admin@" + "10.0.0.1\n" is "admin@10.0.0.1". `write` strips the
            // newline's kin and gives Section the store's name pass.
            write(cell, into: &rows[anchor], column: column)
            return
        case .block(let pasted):
            // Only the PASTED text spreads, from the anchor, which it replaces
            // with its first value like a spreadsheet range paste. Spreading
            // the field's whole value made the text after the caret one more
            // row that silently overwrote the cell below the block
            // ("Flo|or 9" + "Floor 1\nFloor 2\n" filed "or 9" on row 3).
            text = pasted
        }
        let block = BulkHostParser.block(from: text, preservingEmptyRows: true)
        if let refused = block.rejectedHeader {
            // The anchor cell still holds the raw block at this point. It gets
            // its PREVIOUS text back, not "": nothing was pasted, so nothing
            // may be lost — a refused header in a Credential cell used to wipe
            // "netops" while the status said nothing was pasted.
            write(previous, into: &rows[anchor], column: column)
            refuseHeader(refused)
            return
        }
        // The raw block must never be left sitting in the cell it was dropped
        // in — a block with tabs and newlines in a single-line cell is what
        // must not happen. The cell gets its PREVIOUS text back, not "": a
        // block that does not write this cell (a header naming other columns,
        // a header-only paste) must leave it as it was. Writing "" here wiped
        // the name when "Host⇥Section" was pasted with the cursor in Name, and
        // wiped "netops" when a Host column was pasted in Credential — the
        // host then saved with the Default credential. A block that DOES write
        // this cell overwrites it below, as any cell it covers. (The pick is
        // left alone for the same reason: the spread clears it for every
        // Credential cell it actually writes.)
        write(previous, into: &rows[anchor], column: column)
        let (limited, note) = capped(block, anchor: anchor)
        // A copied list of addresses lands where the sheet opened, in Name.
        let start = BulkHostParser.landing(limited, on: column, addresses: rows[anchor...].map(\.address))
        let cells = BulkHostParser.spread(block: limited.rows, from: start, columns: limited.columns)
        guard !cells.isEmpty else {
            // The note is the REASON when there is one: at the grid's cap
            // `capped` returns no rows and " · grid is full (2000 rows)",
            // and reporting "nothing looked like a row" for a paste that was
            // perfectly good told the user the wrong thing. `pasteBlock` says
            // it the same way. (The anchor already has its previous text back,
            // so "Nothing was pasted" is literally true.)
            status = note.isEmpty ? String(localized: "Nothing in that paste looked like a row.") : String(localized: "Nothing was pasted") + note
            return
        }
        // Worked out from the grid AS IT IS, before anything is written: which
        // cells are written at all (an empty value past the bottom of the grid
        // is not — it would append a row just to hold nothing), and what the
        // status line may honestly claim.
        let outcome = BulkHostParser.spreadOutcome(cells: cells, anchor: anchor,
                                                   anchorColumn: column, anchorPrevious: previous,
                                                   rowCount: rows.count) { row, column in
            cellText(rows[row], column)
        }
        for index in outcome.writes {
            let cell = cells[index]
            let target = anchor + cell.row
            while rows.count <= target { rows.append(DraftHost()) }
            write(cell.value, into: &rows[target], column: cell.column)
            // A BLOCK paste — anything with a tab or a second line, ONE row
            // with a tab included — that writes the Credential column ends
            // the pick of every row it writes. Kept, a row whose pick named
            // the same text saved netops while the other rows of the very
            // same paste said "core" and saved admin — visible only in a
            // tooltip. (A single plain value — `cellPaste`'s `.single`,
            // handled above — keeps the pick the same as typing it;
            // and `place`, for a paste with no cell focused, writes FRESH
            // rows, so it has no pick to end.)
            if cell.column == .credential { rows[target].pickedCredentialID = nil }
        }
        // Honest counts (`spreadOutcome`): FILLED = got a value; CLEARED = an
        // empty value replaced text that was there. An empty value over an
        // empty cell is neither, and says nothing.
        // "cleared" counts CELLS (a row that got a name while its old address
        // was emptied reports both), so the wording says cells.
        let filled = outcome.filled, cleared = outcome.cleared
        let clearedCells = String(localized: "\(cleared) cells cleared")
        let pasted: String
        if filled > 0 {
            pasted = String(localized: "Pasted \(filled) rows")
                + (cleared > 0 ? " · " + clearedCells : "")
        } else if cleared > 0 {
            pasted = String(localized: "Cleared \(cleared) cells")
        } else {
            pasted = String(localized: "Nothing changed")
        }
        status = pasted + note + headerHint(limited)
    }

    /// The text a row holds in one column — what `spreadOutcome` asks, to
    /// tell a real clear from an empty value over an empty cell.
    private func cellText(_ row: DraftHost, _ column: BulkHostParser.Column) -> String {
        switch column {
        case .name: return row.name
        case .address: return row.address
        case .credential: return row.credentialText
        case .section: return row.sectionText
        case .type: return row.type == .ssh ? "" : row.type.rawValue
        }
    }

    /// What a block turned into, so the caller can say it.
    private enum Placed {
        case rows(Int)
        case column(BulkHostParser.Column, Int)
    }

    /// Said when the first row was KEPT as data but had a header's shape —
    /// several fields, no address, no name this app knows (`ชื่อ,ไอพี`). It
    /// is data, because a Floor column looks exactly the same and losing one
    /// would be worse; this is the line that stops that being a surprise.
    private func headerHint(_ block: BulkHostParser.Block) -> String {
        guard block.firstRowMayBeHeader else { return "" }
        return " · " + String(localized: "First row read as data — a header must use Name, Host / IP, Credential, Group.")
    }

    /// A header this app will not take refuses the whole paste: nothing is
    /// placed, the status line says so, and an alert names every column it
    /// could not match. Guessing was the alternative and it is silent — a
    /// sheet headed `Name,IP,Port` used to land "Name" as a host and shift
    /// every row's Port value into Credential, where it became a username.
    ///
    /// Deferred a turn, like every other alert this sheet raises: the sheet
    /// is still on screen while this runs.
    private func refuseHeader(_ names: [String]) {
        let duplicates = names.filter(BulkHostParser.isAcceptedHeading)
        let unknown = names.filter { !BulkHostParser.isAcceptedHeading($0) }
        // Short enough for the compact layout (icon centred over the text):
        // one line of message, one of detail. The expected-column list is too
        // long to keep it there, so it goes in the status line behind the
        // alert, which is still on screen when it is dismissed.
        var detail: [String] = []
        if !unknown.isEmpty {
            detail.append(unknown.count == 1
                          ? String(localized: "Unknown column “\(unknown[0])”.")
                          : String(localized: "Unknown columns: \(unknown.joined(separator: ", "))."))
        }
        if !duplicates.isEmpty {
            detail.append(duplicates.count == 1
                          ? String(localized: "“\(duplicates[0])” is used twice.")
                          : String(localized: "Repeated columns: \(duplicates.joined(separator: ", "))."))
        }
        status = String(localized: "Header not recognised — nothing was pasted. Use \(BulkHostParser.acceptedHeadingSummary).")
        let informative = detail.joined(separator: " ")
        DispatchQueue.main.async {
            let alert = SheepAlert()
            alert.alertStyle = .warning
            alert.messageText = String(localized: "Header not recognised")
            alert.informativeText = informative
            alert.addButton(withTitle: String(localized: "OK"))
            alert.sheepStyled().runModal()
        }
    }

    /// The row cap, applied wherever rows arrive in bulk. The grid draws every
    /// row it holds, so this is about the sheet staying usable, not about the
    /// source: a 40,000-line paste is as bad as a 40,000-line file.
    private func capped(_ block: BulkHostParser.Block,
                        anchor: Int? = nil) -> (block: BulkHostParser.Block, note: String) {
        // The budget is what the GRID has left, not what this block holds:
        // two 2,000-row pastes must not make a 4,000-row grid.
        let budget = BulkHostParser.rowBudget(anchor: anchor, existing: rows.count,
                                              blankRows: rows.filter(\.isBlank).count,
                                              cap: Self.importRowCap)
        guard block.rows.count > budget else { return (block, "") }
        var trimmed = block
        trimmed.rows = Array(block.rows.prefix(budget))
        // The note names what actually landed and the cap it ran into —
        // "first 2000 rows only" was a lie whenever the grid already held
        // rows and the budget was smaller than that.
        return (trimmed, BulkHostParser.capNote(placed: budget, cap: Self.importRowCap))
    }

    /// A block of parsed text becomes rows in the grid. THE one place that
    /// rule lives: a ⌘V with no cell focused and Import CSV… both come
    /// through here, so a file and the same text on the clipboard cannot
    /// drift apart.
    ///
    /// (The Excel-style ⌘V INSIDE a cell does not: it has an ANCHOR and
    /// writes outwards from it, overwriting what it covers. Same parser, same
    /// `write`, same column order — different question. Rolling it in here
    /// would mean a paste into row 7 landing in row 1.)
    private func placeBlock(_ parsed: BulkHostParser.Block) -> Placed {
        // One field per line is a COLUMN, not a table of one-column rows —
        // a list of IPs must not become 40 hosts named after their address
        // with no address at all.
        if parsed.columns == nil, parsed.rows.allSatisfy({ $0.count == 1 }) {
            let values = parsed.rows.map { $0[0] }
            let column = BulkHostParser.guessColumn(forSingleColumn: values)
            var placed = 0
            for value in values {
                var row = DraftHost()
                write(value, into: &row, column: column)
                guard place(row) else { break }
                placed += 1
            }
            return .column(column, placed)
        }
        // A header row says which column each field is; without one they are
        // read left to right off `columnOrder`.
        var placed = 0
        for fields in parsed.rows {
            var row = DraftHost()
            for (index, value) in fields.enumerated() {
                let column: BulkHostParser.Column?
                if let map = parsed.columns {
                    column = index < map.count ? map[index] : nil
                } else {
                    column = index < BulkHostParser.columnOrder.count
                        ? BulkHostParser.columnOrder[index] : nil
                }
                guard let column else { continue }
                write(value, into: &row, column: column)
            }
            guard place(row) else { break }
            placed += 1
        }
        return .rows(placed)
    }

    private func describe(_ placed: Placed, imported: Bool) -> String {
        switch placed {
        case .rows(let count):
            if imported {
                return String(localized: "Imported \(count) rows")
            }
            return String(localized: "Pasted \(count) rows")
        case .column(let column, let count):
            let label = columnLabel(column)
            if imported {
                return String(localized: "Imported \(count) \(label) values")
            }
            return String(localized: "Pasted \(count) \(label) values")
        }
    }

    // MARK: Import a file

    private func importFromFile() {
        let panel = NSOpenPanel()
        // An OpenSSH config has no extension: any data file, read by its text.
        panel.allowedContentTypes = [.commaSeparatedText, .tabSeparatedText, .plainText, .json, .data]
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Import")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importFile(at: url)
    }

    /// A block pasted with no cell focused: blank rows first, then the end —
    /// what a paste into the sheet rather than into a cell means.
    private func pasteBlock(_ text: String) {
        // One plain line and no tab is ONE value, comma and all. Without it a
        // name like "Core, floor 3" pasted into the sheet was split at the
        // comma into two columns. `skippingBlankLines`: this paste has no
        // cell to keep coordinates for, so the blank lines Excel puts round a
        // single cell ("Core, floor 3\n\n") do not turn it into a block.
        if let value = BulkHostParser.singleValue(ifPlain: text, skippingBlankLines: true) {
            let column = BulkHostParser.guessColumn(forSingleColumn: [value])
            var row = DraftHost()
            write(value, into: &row, column: column)
            if place(row) {
                status = String(localized: "Pasted 1 \(columnLabel(column)) value")
            } else {
                status = String(localized: "Nothing was pasted") + BulkHostParser.capNote(placed: 0,
                                                                         cap: Self.importRowCap)
            }
            return
        }
        let block = BulkHostParser.block(from: text)
        if let refused = block.rejectedHeader {
            refuseHeader(refused)
            return
        }
        guard !block.isEmpty else {
            status = String(localized: "Nothing in the clipboard looked like a row.")
            return
        }
        let (parsed, note) = capped(block)
        status = describe(placeBlock(parsed), imported: false) + note + headerHint(parsed)
    }

    /// A file goes through exactly the path a paste does — same parser, same
    /// placement — so "it worked from the clipboard but not from the file" is
    /// not a thing that can happen.
    private func importFile(at url: URL) {
        let name = url.lastPathComponent
        // Asked BEFORE the file is read: a host list is a few hundred lines,
        // and reading whatever was dropped here whole, on main, cost ten
        // seconds and 780 MB on a 64 MB file before the content gate below
        // got to say no.
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard BulkHostParser.importSizeAllowed(bytes: bytes) else {
            status = String(localized: "\(name) is too large to be a host list.")
            return
        }
        guard let fileText = Self.readText(at: url) else {
            // Said in the status line, not an alert: the sheet is already on
            // screen and a modal over a sheet for "wrong file" is a lot.
            status = String(localized: "Could not read \(name)")
            return
        }
        // JSON or an OpenSSH config becomes the table a paste would be
        // (`HostListCodec.sheetText`), then the same path (6.0 (57)).
        var text = fileText
        var extra = ""
        // Another terminal's session list (6.1 (17)): PuTTY, SecureCRT,
        // MobaXterm, a hosts file — read straight into the same rows.
        if let source = HostListImporters.detect(text) {
            let entries = HostListImporters.entries(text, as: source)
            guard !entries.isEmpty else {
                status = String(localized: "Nothing in \(name) looked like a host.")
                return
            }
            text = HostListCodec.sheetText(entries)
        } else {
        switch HostListCodec.detect(BulkHostParser.unbroken(text)) {
        case .json:
            guard let entries = HostListCodec.entries(fromJSON: text), !entries.isEmpty else {
                status = String(localized: "Nothing in \(name) looked like a host.")
                return
            }
            text = HostListCodec.sheetText(entries)
            extra = Self.jumpNote(entries)
        case .sshConfig:
            let read = HostListCodec.entries(fromSSHConfig: text)
            // ssh refuses the whole file for it, so do we (Fable round 16).
            if let line = read.invalidLine {
                status = String(localized: "\(name), line \(line): a quote is not closed.")
                return
            }
            guard !read.entries.isEmpty else {
                status = String(localized: "Nothing in \(name) looked like a host.")
                return
            }
            text = HostListCodec.sheetText(read.entries)
            extra = Self.jumpNote(read.entries)
        case .csv:
            break
        }
        }
        let parsed = BulkHostParser.block(from: text)
        if let refused = parsed.rejectedHeader {
            refuseHeader(refused)
            return
        }
        // Most of a host list is hosts — asked of the COLUMN that holds
        // them, not of every field: counting `looksLikeAddress` per field
        // refused a perfectly good CSV of `core-sw-01` hostnames, which have
        // no dots in them at all.
        if !parsed.rows.isEmpty, !BulkHostParser.looksLikeHostList(parsed, text: text) {
            status = String(localized: "This doesn't look like a host list — \(name) was not imported.")
            return
        }
        // A cap, because the grid is a view of every row at once: 2,000 is
        // far past any real list and still opens.
        guard !parsed.isEmpty else {
            status = String(localized: "Nothing in \(name) looked like a row.")
            return
        }
        let (limited, note) = capped(parsed)
        status = String(localized: "\(describe(placeBlock(limited), imported: true)) from \(name)")
            + note + headerHint(limited) + extra
    }

    /// A jump host in the file is not a column here: said, not dropped silently.
    private static func jumpNote(_ entries: [HostListCodec.Entry]) -> String {
        let count = entries.filter { $0.jump != nil }.count
        return count == 0 ? "" : " " + String(localized: "\(count) jump hosts were not imported — set them with Via Jump Server.")
    }

    /// The file's bytes as text — `BulkHostParser.decodeImport` decides the
    /// encoding: UTF-16 by its byte-order mark first (Excel's "UTF-16 Unicode
    /// Text", Numbers' UTF-16 CSV), then UTF-8, then Latin-1 as the last
    /// resort. Latin-1 decodes ANY byte sequence, so this fails only when the
    /// file cannot be read at all, which is the one case worth reporting.
    private static func readText(at url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return BulkHostParser.decodeImport(data)
    }

    // MARK: Add

    static let sectionRules = String(localized: "The subgroup this host goes into, INSIDE the group above — a floor, a rack, a role. A path goes deeper: Bldg 1/Floor 2. Leave it empty and the host goes straight into the group. A subgroup you already have takes it; anything else creates the subgroup. Per row: two hosts in one paste can go into two different subgroups.")

    /// The subgroups that already exist below the group this batch is going
    /// to, as paths — the chevron offers those, and typing anything else
    /// makes a new one. An EMPTY subgroup is offered like any other.
    private var sectionsInChosenGroup: [String] {
        switch groupChoice {
        case .existing(let id): return GroupTree.relativePaths(below: id, in: store.groups)
        case .new: return []
        }
    }

    static let credentialRules = String(localized: "Leave it empty to use the Default credential above. Type the name or the username of a saved credential to use that one. Any other text is this host's username on its own — no credential, so connecting asks for a password. A credential named here also wins over a user@ written in the Host / IP cell.")

    /// `meaning(of:)` in words: its two fixed answers are translated, a
    /// credential's own username is shown as it is.
    static func meaningLabel(_ meaning: String) -> String {
        switch meaning {
        case "username": return String(localized: "username")
        case "credential": return String(localized: "credential")
        default: return meaning
        }
    }

    /// What the Credential cell's text resolves to: the credential this row
    /// will use, and the username to save when it is not one of ours.
    ///
    /// The candidates are looked up before the choice is made, so a stale id
    /// (a credential deleted from under the sheet) counts as absent rather
    /// than travelling into hosts.json pointing at nothing;
    /// `BulkHostParser.credentialChoice` then applies the rule the three
    /// meanings come from — text that names no saved credential does NOT fall
    /// back to the default, it is a different login.
    private func resolved(_ row: DraftHost, in lookup: BulkHostParser.CredentialLookup) -> (credential: Credential?, username: String) {
        let text = row.credentialText.trimmingCharacters(in: .whitespacesAndNewlines)
        // The PICK first (by id, while it still describes the cell), then the
        // text rules — one pure function, tested in the harness.
        let matched = lookup.id(for: text, picked: row.pickedCredentialID)
            .flatMap { credentialStore.credential(for: $0)?.id }
        let typedUsername = matched == nil ? text : ""
        let fallback = credentialStore.credential(for: defaultCredentialID)
        let chosen = BulkHostParser.credentialChoice(
            rowCredential: matched,
            pastedUsername: typedUsername,
            // A `user@` in the Host / IP cell is a login the user wrote; the
            // default credential is the blanket answer for rows that said
            // nothing, and it does not get to overrule one.
            addressUser: BulkHostParser.addressUser(row.address, type: row.type),
            defaultCredential: fallback?.id,
            defaultUsername: fallback?.username ?? ""
        )
        return (credentialStore.credential(for: chosen), typedUsername)
    }

    /// True when this row's `user@` is what decides its login, because it
    /// names someone other than the default credential's user. The Host / IP
    /// field is coloured for it: the row is NOT getting the default, and that
    /// is the one thing the cells alone do not say.
    private func addressUserWins(_ row: DraftHost) -> Bool {
        guard row.credentialText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let fallback = credentialStore.credential(for: defaultCredentialID) else { return false }
        let user = BulkHostParser.addressUser(row.address, type: row.type)
        return !user.isEmpty && user != fallback.username
    }

    /// The other side of the same question: this row's Credential cell names
    /// a credential whose username is NOT the `user@` written in the address.
    /// The cell wins (it carries the password), but silently overruling
    /// something the user typed is how `netops@10.0.0.1` came to log in as
    /// admin — so the address is marked.
    private func credentialBeatsAddressUser(_ row: DraftHost) -> Bool {
        let text = row.credentialText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty,
              let id = credentialLookup.id(for: text, picked: row.pickedCredentialID),
              let credential = credentialStore.credential(for: id) else { return false }
        let user = BulkHostParser.addressUser(row.address, type: row.type)
        return !user.isEmpty && user != credential.username
    }

    /// Why this row's Host / IP field is marked, or nil when it is not.
    private func addressWarning(_ row: DraftHost) -> String? {
        if addressUserWins(row) {
            return String(localized: "The user@ in this address wins over the Default credential — this host will ask for a password.")
        }
        if credentialBeatsAddressUser(row) {
            return String(localized: "The Credential cell's login wins over the user@ in the address.")
        }
        return nil
    }

    /// The caption beside the cell: the credential's own username when the
    /// text names one of ours, the word "username" when it does not, and
    /// nothing at all when the cell is empty (the Default row above already
    /// says what empty means).
    private func meaning(of row: DraftHost) -> String? {
        let trimmed = row.credentialText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let id = credentialLookup.id(for: trimmed, picked: row.pickedCredentialID),
              let credential = credentialStore.credential(for: id) else { return "username" }
        return credential.username.isEmpty ? "credential" : credential.username
    }

    private func add() {
        // Asked again now, not read off the last render: the group can have
        // gone in between. The sheet stays open whenever nothing is saved —
        // closing it took every typed row with it.
        if case .existing = groupChoice, chosenGroup == nil {
            groupGone(named: nil)
            return
        }
        // Every row as the host it makes, and which of them are new: the
        // preview's own answer (`AddHostsPreview`), so what it showed is what
        // is saved.
        let made = hostRows(rows)
        let warnings = tree(of: made).warnings
        func count(_ reasons: Set<AddHostsPreview.Warning>) -> Int { warnings.values.count { reasons.contains($0) } }
        let landing = made.filter { warnings[$0.id]?.skips != true }
        let hosts = landing.compactMap(\.host)
        guard !hosts.isEmpty else {
            status = String(localized: "No hosts were added.")
            return
        }
        // Counted only over what is new to the target group — `landing` — and
        // over the real tree, because the depth rule leaves a labeled row
        // loose in a group at the cap and the line must say what really
        // landed. `declared` as well: an EMPTY subgroup is a real one, and a
        // row typed as "floor  2" joins it exactly as it will when the store
        // writes it.
        let filed = BulkHostParser.filedSummary(hosts: hosts, existing: [], declared: sectionsInChosenGroup,
                                                groups: store.groups, root: chosenGroup?.id)
        // Only the rows that land: a correction to a row that was in the group
        // already never reached anything.
        let hygiene = BulkHostParser.hygieneReport(forRows: landing.compactMap(\.raw), landingIn: [])

        let stats: GroupImportStats
        let groupName: String
        if let group = chosenGroup {
            groupName = group.name
            // `.merge`: hosts whose address+port+username is new are appended
            // and everything already there is left exactly as it is. A paste
            // must never overwrite a host someone configured by hand.
            stats = store.applyImport(
                HostGroup(id: group.id, name: group.name, hosts: hosts),
                action: .merge,
                replace: [:]
            )
            // Each host carries its own subgroup path (`Host.section`), so
            // `applyImport` files them as it adds them — nothing to apply
            // afterwards, and a host that was already there stays where it is.
        } else {
            groupName = trimmedNewGroupName
            let roots = Set(GroupTree.children(of: nil, in: store.groups).map(\.id))
            // A taken name was already refused above, so `uniqueGroupName`
            // inside applyImport has nothing to renumber.
            stats = store.applyImport(
                HostGroup(name: groupName, hosts: hosts),
                action: .createNew,
                replace: [:]
            )
            // The new group goes in the workspace being shown.
            WorkspaceDefaults.adoptNewRoots(since: roots, groups: store.groups)
        }

        dismiss()
        report(added: stats.addedHosts,
               existed: count([.alreadySaved]) + hosts.count - stats.addedHosts,
               skipped: count([.invalid, .console]),
               repeated: count([.repeated]),
               // The name the STORE used: hygiene caps it at 64 characters
               // and `uniqueGroupName` may have renumbered it, so the name
               // typed into the field is not always the name that exists.
               group: stats.groupName ?? groupName,
               filed: filed,
               hygiene: hygiene.summary)
    }

    /// Said out loud, because "Add 13 Hosts" landing 11 of them is exactly
    /// the kind of quiet difference someone finds a week later.
    /// Deferred a turn like `SidebarView.reportNameTaken`: the sheet is still
    /// on screen while this runs, and an alert stacked on a sheet is a mess.
    private func report(added: Int, existed: Int, skipped: Int, repeated: Int,
                        group: String, filed: (hosts: Int, sections: Int), hygiene: String?) {
        // The COUNT goes on the message line and the rest stays short. (The
        // reason used to be layout — NSAlert left-aligned long text; since
        // 4.2 (2) every alert is a SheepAlert that stays centred, so it is
        // only readability now.)
        let message = String(localized: "Added \(added) hosts to “\(group)”.")
        // ONE line for everything, zeros left out, and the words kept short:
        // "4 filed · 2 existed · 1 repeated · 1 skipped." reads at a glance;
        // the same facts as three sentences did not.
        var counts: [String] = []
        if added > 0, filed.hosts > 0 {
            // On its own it can say where they went; beside other counts it
            // stays two words so the line stays one line.
            let alone = existed == 0 && repeated == 0 && skipped == 0
            counts.append(alone
                          ? String(localized: "\(filed.hosts) filed in \(filed.sections) subgroups")
                          : String(localized: "\(filed.hosts) filed"))
        }
        if existed > 0 { counts.append(String(localized: "\(existed) existed")) }
        if repeated > 0 { counts.append(String(localized: "\(repeated) repeated")) }
        if skipped > 0 { counts.append(String(localized: "\(skipped) skipped")) }
        var detail: [String] = []
        if !counts.isEmpty { detail.append(counts.joined(separator: " · ") + ".") }
        // The hygiene report is the one part that cannot be short: it names
        // every correction made to the user's own data.
        let informative = (detail + (hygiene.map { [$0] } ?? [])).joined(separator: "\n")
        DispatchQueue.main.async {
            let alert = SheepAlert()
            alert.alertStyle = .informational
            alert.messageText = message
            alert.informativeText = informative
            alert.addButton(withTitle: String(localized: "OK"))
            alert.sheepStyled().runModal()
        }
    }
}

/// Add Hosts ▸ ⓘ (6.1 (9)): an example for every type and every file
/// Import… reads — written the way the parser takes them (`HostType(word:)`,
/// `BulkHostParser`, `HostListCodec`).
struct ImportExamples: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                section("Types") {
                    Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 5) {
                        ForEach(Array(HostListCodec.Examples.types.enumerated()), id: \.offset) { _, row in
                            GridRow {
                                Text(row.type.badge)
                                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                                    .foregroundStyle(Theme.badgeColor(row.type))
                                    .frame(width: 32, height: 16)
                                    .background(RoundedRectangle(cornerRadius: 4).fill(Theme.badgeColor(row.type).opacity(0.18)))
                                Text(row.name).font(.system(size: 11))
                                Text(row.host).font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.dimText)
                                Text(row.words).font(.system(size: 10)).foregroundStyle(Theme.dimText)
                            }
                        }
                    }
                }
                section("CSV") { code(HostListCodec.Examples.csv) }
                section("JSON") { code(HostListCodec.Examples.json) }
                section("OpenSSH config") { code(HostListCodec.Examples.sshConfig) }
                // A form to fill in elsewhere and import back (6.1 (17)).
                HStack(spacing: 8) {
                    Button("Save CSV Template…") { Self.saveTemplate(.csv) }
                    Button("Save JSON Template…") { Self.saveTemplate(.json) }
                }
            }
            .padding(14)
        }
        .frame(width: 520, height: 470)
    }

    private static func saveTemplate(_ format: HostListCodec.Format) {
        guard let text = HostListCodec.Templates.text(format) else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = HostListCodec.Templates.fileName(format)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try text.write(to: url, atomically: true, encoding: .utf8) } catch { NSSound.beep() }
    }

    private func section(_ title: LocalizedStringKey, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 12, weight: .semibold))
            content()
        }
    }

    private func code(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, design: .monospaced))
            .textSelection(.enabled)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.well))
    }
}

/// One node of the Add Hosts preview: its row (level bar, name, count; dim
/// when the subgroup exists already and gets nothing new), the new hosts in
/// it, then its subgroups. A host drags onto any node; its menu moves it too.
struct AddHostsPreviewNode: View {
    let node: AddHostsPreview.Node
    let all: [AddHostsPreview.Node]
    let active: UUID?
    let move: (UUID, String) -> Void
    let select: (UUID) -> Void
    @State private var targeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(GroupIconSheet.color(GroupTree.levelColor(depth: node.depth)))
                    .frame(width: 3, height: 14)
                Text(node.name).font(.system(size: 12, weight: node.path.isEmpty ? .semibold : .regular)).lineLimit(1)
                if node.count > 0 { Text("\(node.count)").font(.system(size: 11)).foregroundStyle(Theme.dimText) }
                Spacer(minLength: 0)
            }
            .frame(height: 22)
            .padding(.leading, CGFloat(indent) * SidebarMetrics.step)
            .opacity(node.exists && node.count == 0 ? 0.45 : 1)
            .background(RoundedRectangle(cornerRadius: 4).fill(Theme.accent.opacity(targeted ? 0.25 : 0)))
            .onDrop(of: [AddHostsDrag.type], isTargeted: $targeted) { providers in
                let path = node.path
                return AddHostsDrag.row(in: providers) { move($0, path) }
            }
            .help(node.exists ? String(localized: "Saved already") : String(localized: "Made when you press Add"))
            ForEach(node.rows, id: \.row.id) { entry in
                hostRow(entry.row, warning: entry.warning)
            }
            ForEach(node.children) { child in
                AddHostsPreviewNode(node: child, all: all, active: active, move: move, select: select)
            }
        }
    }

    /// The top node is not indented; each level below it one sidebar step.
    private var indent: Int { node.names.count }

    private func hostRow(_ row: AddHostsPreview.Row, warning: AddHostsPreview.Warning?) -> some View {
        // The name alone: the address is in the grid beside it (and the tooltip).
        HStack(spacing: 6) {
            Text(row.name).font(.system(size: 12)).lineLimit(1)
                .foregroundStyle(warning == nil ? Theme.tabText : Theme.warn)
            if warning != nil { Image(systemName: "exclamationmark.triangle").font(.system(size: 10)).foregroundStyle(Theme.warn) }
            Spacer(minLength: 0)
        }
        .frame(height: 20)
        .padding(.leading, CGFloat(indent + 1) * SidebarMetrics.step)
        .padding(.trailing, 4)
        .background(RoundedRectangle(cornerRadius: 4).fill(Theme.ink.opacity(active == row.id ? 0.10 : 0)))
        .contentShape(Rectangle())
        .onTapGesture { select(row.id) }
        .onDrag { AddHostsDrag.provider(for: row.id) }
        .help(Self.reason(warning) ?? row.host?.address ?? row.name)
        .contextMenu {
            Menu("Move to") {
                ForEach(all) { target in
                    Button(target.names.isEmpty ? target.name : target.names.joined(separator: GroupTree.shownSeparator)) { move(row.id, target.path) }
                }
            }
        }
    }

    static func reason(_ warning: AddHostsPreview.Warning?) -> String? {
        switch warning {
        case .invalid: String(localized: "Skipped at Add: no usable address")
        case .console: String(localized: "Skipped at Add: a console stays in Recent, not in a group")
        case .alreadySaved: String(localized: "Already saved in this group")
        case .repeated: String(localized: "In this list twice")
        case .tooDeep: String(localized: "Its path is deeper than a subgroup may go: filed at the deepest level allowed")
        case nil: nil
        }
    }
}

/// A grid cell (6.1 (17), the owner: a cleaner, modern table): plain text
/// until it has the keyboard — then a soft fill and the accent edge — so the
/// table reads as a list, not a wall of boxes.
struct GridCell: ViewModifier {
    /// The text's distance from the cell's edge; the headings share it.
    static let inset: CGFloat = 6
    let focused: Bool
    func body(content: Content) -> some View {
        content
            .font(.system(size: 12))
            .padding(.horizontal, Self.inset)
            .frame(height: 22)
            .background(RoundedRectangle(cornerRadius: 5).fill(Theme.ink.opacity(focused ? 0.08 : 0)))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(Theme.accent.opacity(focused ? 0.8 : 0), lineWidth: 1))
    }
}
