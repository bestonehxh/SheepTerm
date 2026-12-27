import SwiftUI

/// Snippets → Broadcast to Tabs… (⌘⇧B): one line — or, since 6.1 (46),
/// several, each tab pacing them against its own device — typed into every
/// ticked SSH/serial tab. Deliberately a form with a Send button and not a mirror of
/// keystrokes — a slip here lands on every device at once, so each send is
/// one deliberate act with the targets visible. The plan is `BroadcastPlan`
/// (pure, harness-tested); this sheet only ticks and sends.
struct BroadcastSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var text: String

    /// `text`, `samples`: what the box starts with and tabs to list instead of
    /// the open ones (the off-screen picture; neither in the app).
    init(text: String = "", samples: [BroadcastPlan.Candidate]? = nil) {
        _text = State(initialValue: text)
        self.samples = samples
        _ticked = State(initialValue: Set((samples ?? []).dropLast().map(\.id)))
    }
    private let samples: [BroadcastPlan.Candidate]?
    @State private var pickingSnippet = false
    /// As ticked: read through `ticks`, which follows a tab's reconnect.
    @State private var ticked: Set<UUID>
    /// Every tab that has been in the list since the sheet opened.
    @State private var seen: Set<UUID> = []
    /// Bumped when an open tab connects, drops or is renamed: the tabs are
    /// their own observable objects, and the list is read from them.
    @State private var tabChanges = 0
    @State private var lastReport: String?
    /// Tabs still taking an earlier Send's lines (`AppModel.takingLines`).
    @State private var busy: Set<UUID> = []
    @State private var variablesRequest: SnippetVariablesRequest?

    private var candidates: [BroadcastPlan.Candidate] {
        _ = tabChanges
        return samples ?? model.tabs.map { tab in
            let kind: ConnectionKind
            switch tab.content {
            case .local: kind = .local
            case .ssh: kind = .ssh
            case .serial(let c): kind = c.isShared ? .web : (c.isTelnet ? .telnet : .serial)
            case .web, .files, .ping, .desktop: kind = .web
            }
            return BroadcastPlan.Candidate(id: tab.id, title: tab.title, kind: kind, status: tab.statusInfo, willReconnect: tab.reconnectPending && model.autoReconnect)
        }
    }

    private var eligible: [BroadcastPlan.Candidate] { BroadcastPlan.eligible(candidates) }

    private var ticks: Set<UUID> { BroadcastPlan.following(ticked, model.sessionMoves) }
    private var targets: [UUID] { BroadcastPlan.targets(ticks, among: candidates) }
    private var overLimit: Bool { !BroadcastPlan.withinLimits(BroadcastPlan.lines(text)) }
    private var canSend: Bool { !BroadcastPlan.targets(ticks, among: candidates, busy: busy).isEmpty && !BroadcastPlan.lines(text).isEmpty && !overLimit }

    /// Flat (the owner: "ต้องการมินิมอล"): one thin row with the title and
    /// the buttons, then the commands in a small terminal (`CommandBox`) and the
    /// tabs they go to. No lines, no footer. The tabs' column is only there when there is one.
    /// Return is a new line, ⌘Return (or the button) sends.
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                SheetBarButton(symbol: "xmark", name: "Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Text("Broadcast to Tabs")
                    .fontWeight(.semibold)
                    .lineLimit(1)
                    .padding(.horizontal, 4)
                    .help("Types each line, then Return, into every ticked tab. Only connected SSH and serial tabs are listed; local shells are not.")
                Group {
                    if overLimit {
                        Text("Safe Paste Limit").foregroundStyle(.red)
                    } else if let lastReport {
                        Text(lastReport).foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                Spacer(minLength: 0)
                if !model.snippetStore.snippets.isEmpty {
                    SheetBarButton(symbol: "text.badge.plus", name: "Insert Snippet") { pickingSnippet = true }
                        .popover(isPresented: $pickingSnippet, arrowEdge: .bottom) {
                            SnippetPickList(snippets: model.snippetStore.snippets) { snippet in
                                text = BroadcastPlan.inserting(snippet.text, into: text)
                                pickingSnippet = false
                            }
                            .frame(width: 320, height: 160)
                        }
                }
                SheetBarButton(symbol: "paperplane.fill", name: "Send", lit: true) { send() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!canSend)
            }
            .sheetBar()
            HStack(spacing: 0) {
                CommandBox(text: $text,
                           example: eligible.isEmpty ? String(localized: "No connected SSH or serial tab to send to.") : "show clock",
                           onCancel: { dismiss() })
                    .padding(.init(top: 2, leading: 8, bottom: 8, trailing: 8))
                if !eligible.isEmpty {
                    targetList.frame(width: 150).padding(.trailing, 4)
                }
            }
        }
        .resizableSheet(min: CGSize(width: 380, height: 140), ideal: CGSize(width: 500, height: 200))
        .sheepSheetChrome()
        .background {
            ForEach(model.tabs) { tab in TabWatch(tab: tab) { tabChanges += 1 } }
        }
        .onChange(of: eligible.map(\.id), initial: true) { _, now in
            ticked = BroadcastPlan.ticks(ticks, seen: seen, now: now, coming: candidates.contains(where: \.isComing))
            seen.formUnion(now)
        }
        // A run's end is nobody's published change.
        .task {
            while !Task.isCancelled {
                let now = model.takingLines
                if now != busy { busy = now }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        .sheet(item: $variablesRequest) { request in
            SnippetVariablesSheet(request: request)
        }
    }

    private struct TabWatch: View {
        @ObservedObject var tab: SessionTab
        let changed: () -> Void

        var body: some View {
            Color.clear
                .onChange(of: tab.statusInfo) { changed() }
                .onChange(of: tab.title) { changed() }
        }
    }

    /// One tick for the "all" box: SwiftUI draws the dash when they differ.
    private struct Tick { let on: Binding<Bool> }

    private func tick(_ id: UUID) -> Binding<Bool> {
        Binding(get: { ticks.contains(id) },
                set: { on in ticked = on ? ticks.union([id]) : ticks.subtracting([id]) })
    }

    /// Where the lines go: a round tick and the name; a tab that is left out
    /// is dimmed. The first row ticks them all.
    private var targetList: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Toggle(sources: eligible.map { Tick(on: tick($0.id)) }, isOn: \.on) {
                    // The sentence does not fit the column in every language.
                    ViewThatFits(in: .horizontal) {
                        Text("\(targets.count) of \(eligible.count) selected")
                        Text(verbatim: "\(targets.count) / \(eligible.count)")
                            .accessibilityLabel("\(targets.count) of \(eligible.count) selected")
                    }
                    .font(.system(size: 11))
                }
                .toggleStyle(HostTickStyle(quiet: true))
                .help(targets.count == eligible.count ? "Tick None" : "Tick All")
                // Split panes: the sessions side by side in the current tab.
                if let panes = model.selectedWorkspace?.sessions, panes.count > 1 {
                    Button { ticked = Set(eligible.map(\.id)).intersection(panes) } label: { Image(systemName: "rectangle.split.2x1") }
                        .buttonStyle(ChromeIconButtonStyle(width: 22, height: 18))
                        .help("Tick This Tab's Panes")
                }
            }
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(eligible, id: \.id) { tab in
                        Toggle(isOn: tick(tab.id)) { Text(tab.title).font(.system(size: 12)) }
                            .toggleStyle(HostTickStyle())
                            .help(StatusInfoDisplay.text(tab.status) ?? "")
                    }
                }
                .padding(.bottom, 6)
            }
        }
        .padding(.top, 2)
    }

    /// A whole row to click, with the pointer's soft box behind it.
    private struct HostTickStyle: ToggleStyle {
        /// The "all" row: no colour of its own.
        var quiet = false

        func makeBody(configuration: Configuration) -> some View {
            let lit = configuration.isOn || configuration.isMixed
            Button { configuration.isOn.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: configuration.isMixed ? "minus.circle.fill" : (lit ? "checkmark.circle.fill" : "circle"))
                        .font(.system(size: 12))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(lit ? Color.white : Theme.dimText.opacity(0.7),
                                         quiet ? Theme.dimText.opacity(0.7) : Theme.accent)
                    configuration.label
                        .lineLimit(1)
                        .foregroundStyle(lit && !quiet ? Theme.tabText : Theme.dimText)
                    Spacer(minLength: 0)
                }
            }
            .buttonStyle(RowStyle())
        }
    }

    private struct RowStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label.modifier(RowBox(pressed: configuration.isPressed))
        }
    }

    private struct RowBox: ViewModifier {
        let pressed: Bool
        @State private var hovering = false

        func body(content: Content) -> some View {
            content
                .padding(.horizontal, 6)
                .frame(height: 22)
                .background(Theme.ink.opacity(pressed ? 0.14 : (hovering ? 0.07 : 0)),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }
    }

    private func send() {
        // One press, one Send: ⌘Return held down repeats.
        if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return }
        busy = model.takingLines
        guard !overLimit, !BroadcastPlan.targets(ticks, among: candidates, busy: busy).isEmpty else { return }
        // {{name}} / {{name=default}} in the lines: ask once, then the same
        // text goes to every ticked tab. The template is what would be sent
        // (controls out, blank lines gone).
        let template = BroadcastPlan.lines(text).joined(separator: "\n")
        guard !template.isEmpty else { return }
        let chosen = ticks
        if SnippetVariables.hasPlaceholders(template) {
            // The ticks are the ones at Send; which of those tabs is still
            // connected is looked up when the values are in.
            variablesRequest = SnippetVariablesRequest(title: String(localized: "Broadcast"), template: template) { filled in
                dispatch(filled, to: chosen)
            }
            return
        }
        dispatch(template, to: chosen)
    }

    /// One line: the old Send. Several: each tab paces them itself
    /// (`AppModel.broadcastLines`). Only a tab that took the (first) line is
    /// counted; one still taking an earlier Send's lines gets nothing.
    private func dispatch(_ text: String, to chosen: Set<UUID>) {
        let lines = BroadcastPlan.lines(text), tabs = candidates, model = model
        guard !lines.isEmpty else { return }
        let asked = BroadcastPlan.following(chosen, model.sessionMoves)
        let ids = BroadcastPlan.targets(asked, among: tabs, busy: model.takingLines)
        guard !ids.isEmpty else { report(0, of: asked); return }
        guard BroadcastPlan.withinLimits(lines),
              let confirmed = Self.confirmDangerous(lines, to: ids, model: model) else { return }
        if lines.count == 1 {
            report(model.broadcast(BroadcastPlan.sends(text: lines[0], to: Set(ids), among: tabs), confirmed: confirmed), of: asked)
            return
        }
        let started = model.broadcastLines(lines, to: ids)
        busy = model.takingLines
        // After the turn in which each tab's pacer sends its first line.
        DispatchQueue.main.async {
            report(model.takingLines.intersection(started).count, of: asked, lines: lines.count)
        }
    }

    private func report(_ sent: Int, of asked: Set<UUID>, lines: Int = 1) {
        busy = model.takingLines
        guard !BroadcastPlan.keepsReport(sent: sent, asked: asked, running: busy) else { NSSound.beep(); return }
        let tabs = String(localized: "Sent to \(sent) tabs")
        lastReport = lines > 1 ? String(localized: "\(lines) lines") + " · " + tabs : tabs
    }

    /// Danger Command Guard, once for every ticked tab instead of a
    /// card in each: nil = the user cancelled; true = asked and confirmed
    /// (the tabs do not ask again); false = nothing to ask.
    /// Dangerous for ANY target's family counts (`shutdown` is only on the
    /// list for a Linux tab) — otherwise those tabs would each raise a card
    /// behind this sheet instead.
    private static func confirmDangerous(_ lines: [String], to ids: [UUID], model: AppModel) -> Bool? {
        let tabs = ids.count
        let vendors = Set(ids.map { id in model.tabs.first { $0.id == id }?.highlightVendor ?? .auto })
        let families: Set<Vendor> = vendors.isEmpty ? [.auto] : vendors
        let risky = lines.filter { CommandGuard.isDangerous($0, anyOf: families) }
        guard model.confirmDangerousCommands, !risky.isEmpty else { return false }
        let alert = SheepAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Send to \(tabs) tabs?")
        alert.informativeText = risky.joined(separator: "\n")
        alert.addButton(withTitle: String(localized: "Cancel"))   // default: Return cancels
        alert.addButton(withTitle: String(localized: "Send")).hasDestructiveAction = true
        return alert.sheepStyled().runModal() == .alertSecondButtonReturn ? true : nil
    }
}
