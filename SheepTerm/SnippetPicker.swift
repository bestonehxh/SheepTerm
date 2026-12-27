import SwiftUI

/// What ⇧⌘S opens: the tab the picked snippet goes to.
struct SnippetPickRequest: Identifiable {
    let id = UUID()
    let tabID: UUID
}

/// A search field over the snippets, nothing else: type to filter, ↑/↓ to
/// move, Return or a click picks. Shared by Send Snippet… and Broadcast.
struct SnippetPickList: View {
    let snippets: [Snippet]
    let onPick: (Snippet) -> Void

    @State private var query = ""
    @State private var selection = 0
    @FocusState private var focused: Bool

    var body: some View {
        let rows = SnippetSearch.matches(snippets, query)
        VStack(spacing: 0) {
            TextField("Filter", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($focused)
                .noAutoFill()
                .onKeyPress(.downArrow) { move(1, count: rows.count) }
                .onKeyPress(.upArrow) { move(-1, count: rows.count) }
                .onSubmit { if rows.indices.contains(selection) { onPick(rows[selection]) } }
                .onChange(of: query) { selection = 0 }
                .padding(.horizontal, 10)
                .frame(height: PaneVeil.D3.headerHeight)
            if rows.isEmpty {
                Text(snippets.isEmpty ? String(localized: "No snippets yet") : String(localized: "No match"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(rows.enumerated()), id: \.element.id) { index, snippet in
                                Button { onPick(snippet) } label: { row(snippet, selected: index == selection) }
                                    .buttonStyle(.plain)
                                    .id(snippet.id)
                            }
                        }
                        .padding(4)
                    }
                    .onChange(of: selection) {
                        if rows.indices.contains(selection) { proxy.scrollTo(rows[selection].id) }
                    }
                }
            }
        }
        .onAppear { focused = true }
    }

    private func row(_ snippet: Snippet, selected: Bool) -> some View {
        HStack(spacing: 12) {
            Text(snippet.name).font(.system(size: 12)).lineLimit(1).layoutPriority(1)
            Spacer(minLength: 0)
            Text(SnippetSearch.oneLine(snippet))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 6)
        .frame(height: 20)
        .background(selected ? Theme.ink.opacity(0.1) : Color.clear, in: RoundedRectangle(cornerRadius: 5))
        .contentShape(Rectangle())
        .help(snippet.text)
    }

    private func move(_ delta: Int, count: Int) -> KeyPress.Result {
        if count > 0 { selection = min(max(selection + delta, 0), count - 1) }
        return .handled
    }
}

/// Snippets → Send Snippet… (⇧⌘S): pick one by typing part of it; Esc closes.
/// What is sent, and what is asked first, is the menu's own
/// `AppModel.sendSnippet`.
struct SnippetPickerSheet: View {
    let request: SnippetPickRequest
    @EnvironmentObject var model: AppModel
    @ObservedObject private var store = AppModel.shared.snippetStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SnippetPickList(snippets: store.snippets) { snippet in
            // After the sheet is gone: the keyboard is back in the terminal,
            // and a snippet with {{variables}} can put up its own sheet.
            model.afterSheet = {
                model.sendSnippet(snippet, into: request.tabID)
                model.focusActiveTerminal()
            }
            dismiss()
        }
        .frame(width: 360, height: 160)
        .sheepSheetChrome()
        .onExitCommand { dismiss() }
    }
}
