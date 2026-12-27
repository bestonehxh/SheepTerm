import AppKit
import SwiftUI

/// Snippets → Edit Snippets…: the snippets on the left (drag to reorder), the
/// one picked on the right with room for its command. No Save button: Done,
/// ＋ and picking another snippet keep what was typed (`SnippetFormPlan`),
/// and each writes snippets.json once (`SnippetStore`).
struct SnippetsSheet: View {
    @ObservedObject private var store = AppModel.shared.snippetStore
    @Environment(\.dismiss) private var dismiss

    /// The snippet on the right as it is in the list; nil = a new one.
    @State private var editing: Snippet?
    @State private var name: String
    @State private var text: String
    @State private var sendReturn = true
    /// The row lit in the list. The list sets it before the form agrees: a
    /// click the form refuses (`keep`), or one below the rows, puts it back.
    @State private var highlighted: UUID?
    @FocusState private var nameFocused: Bool
    @State private var host = HostWindow()

    /// The new snippet's row, until it is in the list.
    private static let newID = UUID()

    /// `newText`: a line from Command History, to be named and kept.
    init(newText: String? = nil) {
        let first = newText == nil ? AppModel.shared.snippetStore.snippets.first : nil
        _editing = State(initialValue: first)
        _name = State(initialValue: first?.name ?? "")
        _text = State(initialValue: first?.text ?? newText ?? "")
        _sendReturn = State(initialValue: first?.sendReturn ?? true)
    }

    /// Flat, like Broadcast: one thin row, then the names, then the
    /// snippet down to the edge; no boxes, no lines, no footer.
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                SheetBarButton(symbol: "plus", name: "New Snippet") { startNew() }
                SheetBarButton(symbol: "minus", name: "Delete snippet") { deleteCurrent() }
                    .disabled(editing == nil && store.snippets.isEmpty)
                Spacer().frame(width: Self.listWidth - 6 - 2 * 22 - 3 * 2 + 11)
                TextField("Name", text: $name, prompt: Text("Name"))
                    .labelsHidden()
                    .textFieldStyle(.plain)
                    .fontWeight(.semibold)
                    .focused($nameFocused)
                    .noAutoFill()
                SheetBarButton(symbol: "return", name: "Press Return after it", lit: sendReturn) { sendReturn.toggle() }
                    .accessibilityAddTraits(sendReturn ? .isSelected : [])
                SheetBarButton(symbol: "checkmark", name: "Done") { if keep() { dismiss() } }
                    .keyboardShortcut(.defaultAction)
            }
            .sheetBar()
            HStack(spacing: 0) {
                list.frame(width: Self.listWidth).padding(.top, -6)
                CommandBox(text: $text, owner: editing?.id, example: "show interfaces status | include connected",
                           takesFocus: false, onCancel: { dismiss() })
                    .padding(.init(top: 2, leading: 2, bottom: 8, trailing: 8))
            }
        }
        .resizableSheet(min: CGSize(width: 380, height: 140), ideal: CGSize(width: 500, height: 200))
        .sheepSheetChrome()
        .background { HostWindowReader(host: host) }
        // Esc closes it, as Esc closes any Mac sheet — the one way to leave
        // a typed snippet behind on purpose.
        .onExitCommand { dismiss() }
        .onAppear { if editing == nil { nameFocused = true } }
        .onChange(of: store.snippets) { follow() }
    }

    private static let listWidth: CGFloat = 140

    private var list: some View {
        ScrollViewReader { proxy in
            List(selection: $highlighted) {
                ForEach(store.snippets) { snippet in
                    row(snippet.name).tag(snippet.id).id(snippet.id)
                }
                .onMove { store.move(fromOffsets: $0, toOffset: $1) }
                if editing == nil {
                    row(name.isEmpty ? String(localized: "New Snippet") : name).tag(Self.newID).id(Self.newID)
                }
            }
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 20)
            .contentMargins(.vertical, 2, for: .scrollContent)
            .onChange(of: highlighted) { _, id in
                if let id { pick(id) }
                highlighted = shownID
            }
            .onChange(of: editing?.id, initial: true) {
                highlighted = shownID
                proxy.scrollTo(shownID)
            }
        }
    }

    /// The row of the snippet in the form.
    private var shownID: UUID { editing?.id ?? Self.newID }

    private func row(_ title: String) -> some View {
        Text(title).font(.system(size: 12)).lineLimit(1).listRowSeparator(.hidden)
    }

    // MARK: - keeping what was typed

    /// Writes what is in the form if it is not in the list yet. false = it
    /// has no command, so it cannot be kept and the form stays.
    private func keep() -> Bool {
        switch SnippetFormPlan.done(editing: editing, name: name, text: text, sendReturn: sendReturn) {
        case .close: return true
        case .commitThenClose: commit(); return true
        case .stay: NSSound.beep(); return false
        }
    }

    private func commit() {
        if let editing, let now = store.snippets.first(where: { $0.id == editing.id }),
           !SnippetFormPlan.commitAdds(editing: editing, existing: store.snippets) {
            store.update(SnippetFormPlan.merged(editing: editing, now: now, name: name, text: text, sendReturn: sendReturn))
            show(store.snippets.first { $0.id == editing.id })
        } else {
            show(store.add(name: name, text: text, sendReturn: sendReturn))
        }
    }

    private func show(_ snippet: Snippet?) {
        // The Name field takes a new value while it is being edited as an
        // edit: ⌘Z would put the last snippet's name on this one.
        // This sheet's window: a change by Sync comes while another one may
        // have the keyboard.
        if let window = host.window, let editor = window.firstResponder as? NSTextView, editor.isFieldEditor {
            window.makeFirstResponder(nil)
        }
        editing = snippet
        name = snippet?.name ?? ""
        text = snippet?.text ?? ""
        sendReturn = snippet?.sendReturn ?? true
    }

    private func pick(_ id: UUID) {
        guard id != editing?.id, let snippet = store.snippets.first(where: { $0.id == id }), keep() else { return }
        show(snippet)
    }

    private func startNew() {
        guard keep() else { return }
        show(nil)
        nameFocused = true
    }

    /// ＋'s new row goes without being written; a saved snippet leaves the
    /// list. The next one is shown.
    private func deleteCurrent() {
        guard let snippet = editing else { show(store.snippets.last); return }
        let index = store.snippets.firstIndex { $0.id == snippet.id } ?? 0
        store.remove(snippet)
        show(store.snippets.isEmpty ? nil : store.snippets[min(index, store.snippets.count - 1)])
    }

    /// The list changed under the form (Sync): an untouched form follows it;
    /// one being typed in is left alone.
    private func follow() {
        guard let old = editing,
              !SnippetFormPlan.isPending(editing: old, name: name, text: text, sendReturn: sendReturn) else { return }
        let now = store.snippets.first { $0.id == old.id }
        guard now != old else { return }
        let inName = nameFocused
        show(now ?? store.snippets.first)
        if inName { nameFocused = true }
    }
}
