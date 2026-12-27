import AppKit
import SwiftUI

/// The AI panel: a column to the right of the workspace (every pane),
/// View ▸ Show AI Panel (⌥⌘A) or the button after "+" in the tab bar.
/// Quiet on purpose: provider + New Chat, the conversation, the composer.

extension View {
    /// The one attachment point in DetailPane: the workspace, then the panel.
    func aiPanel() -> some View {
        HStack(spacing: 0) {
            self
            AIPanelColumn()
        }
    }
}

/// Tab-bar button right after "+": same size and colour as the bar's other icons.
struct AIPanelToggleButton: View {
    @ObservedObject private var ai = AIPanelChrome.shared

    var body: some View {
        // View ▸ AI Assistant off: no button at all.
        if ai.enabled {
            Button {
                ai.toggle()
            } label: {
                PanelToggleGlyph(trailing: true, open: ai.shown)
            }
            // Accent while the panel is open (the user likes it there).
            .buttonStyle(ChromeIconButtonStyle(tint: ai.shown ? Theme.accent : nil))
            .accessibilityLabel("Show AI Panel")
        }
    }
}

struct AIPanelColumn: View {
    @ObservedObject private var ai = AIPanelChrome.shared

    var body: some View {
        if ai.enabled && ai.shown {
            HStack(spacing: 0) {
                AIPanelResizeHandle()
                AIPanelView()
                    .frame(width: ai.width)
                    .background(KeepsSelection().accessibilityHidden(true))
            }
            // In and out from the right edge, as the sidebar does from the left.
            .transition(.move(edge: .trailing))
        }
    }
}

/// Same shape as `SidebarResizeHandle`: 1 pt line, 9 pt grab strip, the
/// cursor pushed/popped in pairs, persisted once per drag.
private struct AIPanelResizeHandle: View {
    @ObservedObject private var ai = AIPanelChrome.shared
    @State private var start: CGFloat?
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
                                let base = start ?? ai.width
                                if start == nil { start = base }
                                ai.width = min(max(base - value.translation.width, AIPanelModel.widthRange.lowerBound),
                                               AIPanelModel.widthRange.upperBound)
                            }
                            .onEnded { _ in
                                dragging = false
                                start = nil
                                if !hovering, cursorPushed { NSCursor.pop(); cursorPushed = false }
                                UserDefaults.standard.set(ai.width, forKey: AIPanelModel.widthKey)
                            }
                    )
                    .onHover { inside in
                        hovering = inside
                        if inside, !cursorPushed {
                            NSCursor.resizeLeftRight.push(); cursorPushed = true
                        } else if !inside, cursorPushed, !dragging {
                            NSCursor.pop(); cursorPushed = false
                        }
                    }
            )
            .onDisappear {
                if cursorPushed { NSCursor.pop(); cursorPushed = false }
            }
    }
}

struct AIPanelView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject private var ai = AIPanelModel.shared

    var body: some View {
        VStack(spacing: 0) {
            if let session = model.selectedID {
                let conversation = ai.conversation(for: session)
                header(session, conversation)
                Rectangle().fill(Theme.chromeLine).frame(height: 1)
                AIConversationView(session: session, conversation: conversation)
                AIComposer(session: session, conversation: conversation)
            } else {
                Spacer()
                Image(systemName: "sparkles")
                    .font(.system(size: 22, weight: .light))
                    .foregroundStyle(Theme.dimText.opacity(0.5))
                Spacer()
            }
        }
        // The whole column, not just the content's height (an empty panel
        // painted only a stripe).
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { ChromeBackground(zone: .sidebar) }
    }

    private func header(_ session: UUID, _ conversation: AIConversation) -> some View {
        HStack(spacing: 6) {
            Menu {
                ForEach(AIProvider.allCases) { provider in
                    Button(provider.label) { ai.setProvider(provider, for: session) }
                }
            } label: {
                Text(conversation.provider.label)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.tabText.opacity(0.9))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.visible)
            .fixedSize()
            // The model for THIS provider, choosable right here (and in
            // Settings ▸ AI; both read the same preference).
            Menu {
                ForEach(AICLI.models(for: conversation.provider), id: \.self) { model in
                    Button {
                        ai.setModel(model, for: conversation.provider)
                    } label: {
                        if ai.model(for: conversation.provider) == model {
                            Label(AICLI.modelTitle(model, for: conversation.provider), systemImage: "checkmark")
                        } else {
                            Text(AICLI.modelTitle(model, for: conversation.provider))
                        }
                    }
                }
            } label: {
                Text(AICLI.modelTitle(ai.model(for: conversation.provider), for: conversation.provider))
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.dimText)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.visible)
            .fixedSize()
            .accessibilityLabel("Model")
            Spacer()
            AIHistoryButton(session: session, running: conversation.running, current: conversation.historyID)
            Button {
                ai.newChat(for: session)
            } label: {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 12))
            }
            .buttonStyle(ChromeIconButtonStyle())
            .accessibilityLabel("New Chat")
            .help("New Chat")
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
    }
}

// MARK: - History

/// The header's History button: a popover listing saved chats, newest
/// first. Click = reopen in this tab; right-click = Delete; Delete All… at
/// the foot, behind a confirmation.
struct AIHistoryButton: View {
    let session: UUID
    let running: Bool
    let current: UUID
    @ObservedObject private var ai = AIPanelModel.shared
    @State private var shown = false

    var body: some View {
        Button {
            ai.reloadHistory()
            shown.toggle()
        } label: {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 12))
        }
        .buttonStyle(ChromeIconButtonStyle())
        .accessibilityLabel("History")
        .help("History")
        .popover(isPresented: $shown, arrowEdge: .bottom) {
            AIHistoryList(session: session, running: running, current: current) { shown = false }
        }
    }
}

struct AIHistoryList: View {
    let session: UUID
    let running: Bool
    let current: UUID
    let close: () -> Void
    @ObservedObject private var ai = AIPanelModel.shared
    @State private var confirmAll = false

    var body: some View {
        VStack(spacing: 0) {
            if ai.history.isEmpty {
                Image(systemName: "clock")
                    .font(.system(size: 20, weight: .light))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 90)
                    .accessibilityLabel("No saved chats")
            } else {
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(ai.history) { entry in
                            AIHistoryRow(entry: entry, isCurrent: entry.id == current, disabled: running) {
                                ai.openHistory(entry.id, in: session)
                                close()
                            }
                            .contextMenu {
                                Button("Delete", role: .destructive) { ai.deleteHistory(entry.id) }
                            }
                        }
                    }
                    .padding(6)
                }
                // A ScrollView in a popover has no height of its own: size it
                // to the rows, up to about eight.
                .frame(height: min(CGFloat(ai.history.count) * 43 + 12, 360))
                Divider()
                HStack {
                    Spacer()
                    Button("Delete All…", role: .destructive) { confirmAll = true }
                        .buttonStyle(.borderless)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
        }
        .frame(width: 300)
        .alert("Delete all saved chats?", isPresented: $confirmAll) {
            Button("Delete All", role: .destructive) { ai.deleteAllHistory() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This can't be undone.")
        }
    }
}

private struct AIHistoryRow: View {
    let entry: AIHistoryEntry
    let isCurrent: Bool
    let disabled: Bool
    let open: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title)
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .truncationMode(.tail)
                HStack(spacing: 4) {
                    Text(entry.provider.label)
                    if !entry.host.isEmpty {
                        Text("·")
                        Text(entry.host).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 4)
                    Text(entry.updated, format: .relative(presentation: .named))
                }
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background {
                RoundedRectangle(cornerRadius: 6)
                    .fill(isCurrent ? Color.accentColor.opacity(0.18) : (hover ? Color.primary.opacity(0.07) : .clear))
            }
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { hover = $0 }
    }
}

// MARK: - Conversation

private struct AIConversationView: View {
    let session: UUID
    let conversation: AIConversation

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(conversation.messages) { message in
                        AIMessageView(session: session, message: message,
                                      streaming: conversation.running && message.id == conversation.messages.last?.id)
                            .equatable()
                            .id(message.id)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
            }
            .scrollIndicators(.automatic)
            // Opened (the panel toggled back on, another tab's conversation)
            // at the LATEST message, not the first: the anchor for the first
            // layout, and a scroll a turn later for the lazy stack, whose
            // rows below the fold have no height yet on the first pass.
            // Initial offset only: a short conversation still sits under the
            // header, and a resize while reading older messages stays put.
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .onAppear {
                DispatchQueue.main.async { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .onChange(of: conversation.messages.last?.text) { _, _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .onChange(of: conversation.messages.count) { _, _ in
                withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo("bottom", anchor: .bottom) }
            }
        }
    }
}

/// Equatable: a delta re-renders only the row whose text changed, not every
/// message on screen.
private struct AIMessageView: View, Equatable {
    let session: UUID
    let message: AIMessage
    let streaming: Bool

    nonisolated static func == (a: AIMessageView, b: AIMessageView) -> Bool {
        a.session == b.session && a.message == b.message && a.streaming == b.streaming
    }

    var body: some View {
        switch message.role {
        case .user:
            VStack(alignment: .leading, spacing: 6) {
                if !message.text.isEmpty {
                    Text(message.text)
                        .font(.system(size: 12.5))
                        .foregroundStyle(Theme.tabText)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(message.attachments) { attachment in
                    AIAttachmentChip(attachment: attachment, onRemove: nil)
                }
                ForEach(message.images) { image in
                    AIImageChip(image: image, onRemove: nil)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background { ControlFill(zone: .sidebar, cornerRadius: 8) }
        case .assistant:
            VStack(alignment: .leading, spacing: 8) {
                Text(message.provider.label)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Theme.dimText)
                ForEach(Array(AIAnswerRenderCache.shared.rendered(message).enumerated()), id: \.offset) { _, segment in
                    switch segment {
                    case .text(let text):
                        Text(text)
                            .font(.system(size: 12.5))
                            .foregroundStyle(Theme.tabText.opacity(0.92))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    case .code(let body, let configChange):
                        AICodeBlock(session: session, code: body, configChange: configChange)
                    }
                }
                if streaming && message.text.isEmpty {
                    ProgressView().controlSize(.small)
                }
                if let failure = message.failure {
                    Text(AIFailureText.localized(failure, provider: message.provider))
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.destructive)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if message.stopped {
                    Text("Stopped")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.dimText)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

}

/// The panel's failure lines, account reasons and chip summaries come from
/// code shared with the Windows build (no String Catalog there) as fixed
/// English that the harness compares; they are translated here, where the Mac
/// shows them. Anything else — the CLI's own error text — is shown as it came.
enum AIFailureText {
    static func localized(_ failure: String, provider: AIProvider) -> String {
        let name = provider.label
        if failure == AIRunMessages.notInstalled(provider) {
            return String(localized: "\(name) isn't installed — Settings ▸ AI ▸ Install")
        }
        if failure == AIRunMessages.notSignedIn(provider) {
            return String(localized: "\(name) isn't signed in — Settings ▸ AI ▸ Sign In")
        }
        if failure == AIRunMessages.apiKey(provider) {
            return String(localized: "\(name) is signed in with an API key — Settings ▸ AI ▸ Sign In with your account")
        }
        let prefix = "\(name): "
        if failure.hasPrefix(prefix), let detail = detail(String(failure.dropFirst(prefix.count)), name: name) {
            return String(localized: "\(name): \(detail)")
        }
        return detail(failure, name: name) ?? failure
    }

    private static func detail(_ text: String, name: String) -> String? {
        switch text {
        case "usage limit reached — try again later": return String(localized: "usage limit reached — try again later")
        case "couldn't prepare the run": return String(localized: "couldn't prepare the run")
        case "Claude started with tools enabled — stopped. Update Claude Code and try again.":
            return String(localized: "Claude started with tools enabled — stopped. Update Claude Code and try again.")
        case "Claude started with MCP servers — stopped.": return String(localized: "Claude started with MCP servers — stopped.")
        case "Claude is using an API key, not your Claude account — Settings ▸ AI ▸ Sign In.":
            return String(localized: "Claude is using an API key, not your Claude account — Settings ▸ AI ▸ Sign In.")
        case "\(name) returned an error.": return String(localized: "\(name) returned an error.")
        case "\(name) reported an error.": return String(localized: "\(name) reported an error.")
        default:
            let exited = "exited with status "
            if text.hasPrefix(exited), let status = Int(text.dropFirst(exited.count)) {
                return String(localized: "exited with status \(status)")
            }
            return nil
        }
    }

    /// `AIAccountStatus.unknown`'s reason, shown in Settings ▸ AI.
    static func unknownReason(_ why: String) -> String {
        switch why {
        case "didn't answer": return String(localized: "didn't answer")
        case "sign in if needed": return String(localized: "sign in if needed")
        default: return why
        }
    }

    /// `AIAttachment.summary` ("N lines · K secrets removed"), in words.
    static func summary(of attachment: AIAttachment) -> String {
        String(localized: "\(attachment.lineCount) lines · \(attachment.removed) secrets removed")
    }
}

/// Parsed answers, kept per (message id, text length): a streaming answer is
/// parsed once per flush, a finished one once — never on every render.
@MainActor
final class AIAnswerRenderCache {
    static let shared = AIAnswerRenderCache()

    enum Segment {
        case text(AttributedString)
        case code(String, configChange: Bool)
    }

    private var entries: [UUID: (length: Int, segments: [Segment])] = [:]
    static let capacity = 400

    func rendered(_ message: AIMessage) -> [Segment] {
        let length = message.text.utf8.count
        if let hit = entries[message.id], hit.length == length { return hit.segments }
        let segments = AIAnswerParser.segments(message.text).map { segment -> Segment in
            switch segment {
            case .text(let text): return .text(Self.markdown(text))
            case .code(_, let body, let configChange): return .code(body, configChange: configChange)
            }
        }
        if entries.count >= Self.capacity { entries.removeAll(keepingCapacity: true) }
        entries[message.id] = (length, segments)
        return segments
    }

    /// Inline markdown (bold, italics, `code`) with the line breaks kept.
    static func markdown(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}

private struct AICodeBlock: View {
    let session: UUID
    let code: String
    /// Marked "CONFIG CHANGE:" by the model: amber outline and edge, no caption.
    var configChange = false
    @State private var copied = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(Theme.tabText)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .padding(.trailing, 44)
            }
            HStack(spacing: 2) {
                iconButton(copied ? "checkmark" : "doc.on.doc", help: "Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied = false }
                }
                iconButton("arrow.down.to.line", help: "Paste into Tab (no Return)") {
                    AIPanelModel.shared.paste(code, into: session)
                }
            }
            .padding(4)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.tabActive))
        .overlay {
            if configChange {
                RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.warn.opacity(0.75), lineWidth: 1)
            }
        }
        .overlay(alignment: .leading) {
            if configChange {
                UnevenRoundedRectangle(topLeadingRadius: 6, bottomLeadingRadius: 6)
                    .fill(Theme.warn)
                    .frame(width: 3)
            }
        }
    }

    private func iconButton(_ symbol: String, help: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10.5))
        }
        // The bar's icon box, a size down for the row under an answer.
        .buttonStyle(ChromeIconButtonStyle(width: 22, height: 20))
        .accessibilityLabel(help)
    }
}

/// "N lines · K secrets removed"; click to see exactly what is sent.
struct AIAttachmentChip: View {
    let attachment: AIAttachment
    let onRemove: (() -> Void)?
    @State private var expanded = Self.startExpanded

    private static var startExpanded: Bool {
        #if DEBUG
        AIPanelDemo.chipsStartExpanded
        #else
        false
        #endif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 8, weight: .bold))
                    .frame(width: 10)
                Image(systemName: "text.alignleft")
                    .font(.system(size: 10))
                Text(AIFailureText.summary(of: attachment))
                    .font(.system(size: 11))
                    .lineLimit(1)
                Spacer(minLength: 0)
                if let onRemove {
                    Button(action: onRemove) {
                        Image(systemName: "xmark")
                            .font(.system(size: 8.5, weight: .bold))
                            .frame(width: 16, height: 16)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove")
                }
            }
            .foregroundStyle(Theme.dimText)
            .contentShape(Rectangle())
            .onTapGesture { expanded.toggle() }
            if expanded {
                ScrollView([.vertical, .horizontal]) {
                    Text(attachment.text)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(Theme.tabText.opacity(0.85))
                        .textSelection(.enabled)
                        .fixedSize()
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 220)
                .background(RoundedRectangle(cornerRadius: 5).fill(Theme.tabActive))
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background { ControlFill(zone: .sidebar, cornerRadius: 6) }
    }
}

/// A pasted image: a small preview, its size. In the composer it can be
/// removed; under a sent message it is just a record.
struct AIImageChip: View {
    let image: AIImageAttachment
    let onRemove: (() -> Void)?

    var body: some View {
        HStack(spacing: 7) {
            Group {
                if let nsImage = NSImage(data: image.pngData) {
                    Image(nsImage: nsImage).resizable().aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: "photo")
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.dimText)
                }
            }
            .frame(width: 30, height: 30)
            .clipShape(RoundedRectangle(cornerRadius: 5))
            VStack(alignment: .leading, spacing: 1) {
                Text("Image")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.tabText.opacity(0.9))
                Text(image.summary)
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.dimText)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if let onRemove {
                Button(action: onRemove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .bold))
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.dimText)
                .accessibilityLabel("Remove image")
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background { ControlFill(zone: .sidebar, cornerRadius: 6) }
    }
}

// MARK: - Composer

private struct AIComposer: View {
    let session: UUID
    let conversation: AIConversation
    @ObservedObject private var ai = AIPanelModel.shared
    @State private var height: CGFloat = 20

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(conversation.pending) { attachment in
                AIAttachmentChip(attachment: attachment) {
                    ai.removeAttachment(attachment.id, from: session)
                }
            }
            ForEach(conversation.pendingImages) { image in
                AIImageChip(image: image) {
                    ai.removeImage(image.id, from: session)
                }
            }
            if let notice = conversation.notice {
                Text(notice)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.dimText)
                    .padding(.horizontal, 2)
            }
            VStack(spacing: 4) {
                ZStack(alignment: .topLeading) {
                    if conversation.draft.isEmpty {
                        Text("Ask \(conversation.provider.label)")
                            .font(.system(size: 12.5))
                            .foregroundStyle(Theme.dimText.opacity(0.8))
                            .padding(.leading, 5)
                            .allowsHitTesting(false)
                    }
                    AIComposerTextView(
                        text: Binding(get: { conversation.draft }, set: { ai.setDraft($0, for: session) }),
                        height: $height,
                        onSend: { ai.send(for: session) },
                        onImage: { ai.attachImage($0, for: session) })
                        .frame(height: min(max(height, 18), 120))
                        .id(session)
                }
                HStack(spacing: 2) {
                    iconButton("selection.pin.in.out", help: "Attach Selection") { ai.attachSelection(for: session) }
                    iconButton("text.append", help: "Attach New Output") { ai.attachTail(for: session) }
                    iconButton("camera.viewfinder", help: "Capture Terminal") { ai.captureTerminal(for: session) }
                    Spacer()
                    if conversation.running {
                        iconButton("stop.circle.fill", help: "Stop", size: 17, tint: Theme.tabText) { ai.stop(for: session) }
                    } else {
                        iconButton("arrow.up.circle.fill", help: "Send (Return)", size: 17,
                                   tint: ai.canSend(session) ? Theme.accent : Theme.dimText.opacity(0.5)) {
                            ai.send(for: session)
                        }
                        .disabled(!ai.canSend(session))
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.top, 8)
            .padding(.bottom, 4)
            .background(ControlFill(zone: .sidebar, cornerRadius: 9))
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
        .padding(.top, 4)
    }

    private func iconButton(_ symbol: String, help: LocalizedStringKey, size: CGFloat = 12.5, tint: Color? = nil,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size))
        }
        .buttonStyle(ChromeIconButtonStyle(tint: tint))
        .accessibilityLabel(help)
    }
}

/// Multi-line field: Return sends, ⇧Return (or ⌥Return) is a new line.
/// ⌘V with an IMAGE on the clipboard pastes the image into the chat instead
/// of text (an attachment chip appears above the field).
private struct AIComposerTextView: NSViewRepresentable {
    @Binding var text: String
    @Binding var height: CGFloat
    let onSend: () -> Void
    let onImage: (Data) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        let textView = AIPasteTextView()
        textView.onImagePaste = onImage
        textView.delegate = context.coordinator
        textView.drawsBackground = false
        textView.isRichText = false
        textView.allowsUndo = true
        textView.font = .systemFont(ofSize: 12.5)
        textView.textColor = NSColor(Theme.tabText)
        textView.insertionPointColor = NSColor(Theme.accent)
        textView.textContainerInset = NSSize(width: 0, height: 1)
        textView.textContainer?.lineFragmentPadding = 5
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.string = text
        scroll.documentView = textView
        context.coordinator.textView = textView
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = context.coordinator.textView else { return }
        (textView as? AIPasteTextView)?.onImagePaste = onImage
        if textView.string != text {
            textView.string = text
            context.coordinator.measure()
        }
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: AIComposerTextView
        weak var textView: NSTextView?

        init(_ parent: AIComposerTextView) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let textView else { return }
            parent.text = textView.string
            measure()
        }

        func measure() {
            guard let textView, let container = textView.textContainer, let layout = textView.layoutManager else { return }
            layout.ensureLayout(for: container)
            let h = layout.usedRect(for: container).height + 2
            if abs(h - parent.height) > 0.5 {
                DispatchQueue.main.async { self.parent.height = h }
            }
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
            if textView.hasMarkedText() { return false }
            let flags = NSApp.currentEvent?.modifierFlags ?? []
            if flags.contains(.shift) || flags.contains(.option) {
                textView.insertNewlineIgnoringFieldEditor(nil)
                return true
            }
            parent.onSend()
            return true
        }
    }
}

/// The composer's field. An ordinary ⌘V is untouched (super's paste); when the
/// clipboard holds an image — raw PNG/TIFF data or a copied image file — the
/// PNG bytes go to `onImagePaste` and nothing is inserted into the text.
final class AIPasteTextView: NSTextView {
    var onImagePaste: ((Data) -> Void)?

    override func paste(_ sender: Any?) {
        if let png = Self.clipboardPNG() {
            onImagePaste?(png)
            return
        }
        super.paste(sender)
    }

    /// PNG bytes for an image on the general pasteboard, or nil (text paste).
    static func clipboardPNG() -> Data? {
        let pasteboard = NSPasteboard.general
        // A copied image FILE (Finder ⌘C, a screenshot on disk).
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self],
                                             options: [.urlReadingFileURLsOnly: true]) as? [URL] {
            for url in urls where NSImage(contentsOf: url) != nil {
                if let data = try? Data(contentsOf: url), let png = pngData(from: data) { return png }
            }
        }
        // Raw image data (⌘⇧⌃4 screenshots, Preview copies).
        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            guard let data = pasteboard.data(forType: type) else { continue }
            if let png = pngData(from: data) { return png }
        }
        return nil
    }

    static func pngData(from data: Data) -> Data? { AIImagePNG.from(data) }
}

/// PNG bytes for image data in any NSImage-readable format (PNG passes
/// through, TIFF/JPEG/HEIC/others are re-encoded). Paste uses it.
enum AIImagePNG {
    static func from(_ data: Data) -> Data? {
        if let rep = NSBitmapImageRep(data: data), let png = rep.representation(using: .png, properties: [:]) {
            return png
        }
        guard let image = NSImage(data: data), let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }
}
