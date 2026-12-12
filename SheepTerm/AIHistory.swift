import Foundation

// AI panel chat history (ARCHITECTURE.md §22 "History", 6.2 (12)).
//
// Every chat that sent at least one turn is saved after each turn ends, one
// JSON file per chat in Application Support/SheepTerm/ai-history (0700, files
// 0600). Local only: never in Sync, the .sheepterm export or a Backup. Kept:
// the turns' text, the attachments as they were SENT (already masked by
// AISecretMask), the provider, the tab's title and the CLI's own session ids.
// Never kept: the draft, unsent chips and pasted images' bytes (only their
// names). The newest `cap` chats are kept; the oldest go after each save.
//
// Everything here except `AIHistoryStore` is pure (harness: AIHistoryTests).

/// One saved message.
public nonisolated struct AIHistoryMessage: Codable, Equatable, Sendable {
    public struct Attachment: Codable, Equatable, Sendable {
        public var title: String
        public var text: String
        public var removed: Int
    }

    public var role: String          // "user" / "assistant"
    public var text: String
    public var provider: AIProvider
    public var attachments: [Attachment]
    /// Pasted images' names: the bytes are not kept.
    public var images: [String]
    public var failure: String?
    public var stopped: Bool
}

/// One saved chat (one file).
public nonisolated struct AIHistoryRecord: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    public var id: UUID
    public var created: Date
    public var updated: Date
    public var provider: AIProvider
    public var host: String
    public var title: String
    public var messages: [AIHistoryMessage]
    public var claudeSession: String?
    public var claudeStarted: Bool
    public var codexThread: String?
    public var geminiSession: String?
}

/// A row of the History list.
public nonisolated struct AIHistoryEntry: Identifiable, Equatable, Sendable {
    public var id: UUID
    public var title: String
    public var host: String
    public var provider: AIProvider
    public var updated: Date
}

public nonisolated enum AIHistory {
    /// The newest chats kept (the owner, 2026-12-04: 100, no day limit).
    public static let cap = 100
    /// Settings ▸ AI ▸ Keep chat history (on when never set).
    public static let keepKey = "aiKeepHistory"
    public static let titleLimit = 60
    /// The most earlier-turn text a fresh-session retry sends as context
    /// (its NEWEST part).
    public static let contextLimit = 24_000

    public static func isKeeping(_ defaults: UserDefaults) -> Bool {
        defaults.object(forKey: keepKey) == nil ? true : defaults.bool(forKey: keepKey)
    }

    // MARK: Conversation ⇄ record

    /// The record to save for a chat, or nil when there is nothing worth
    /// keeping (no turn sent yet). The turn still streaming is saved as it
    /// stands — the save after it ends replaces it.
    public static func record(from c: AIConversation, host: String, now: Date) -> AIHistoryRecord? {
        guard c.messages.contains(where: { $0.role == .user }) else { return nil }
        let messages = c.messages.map { m in
            AIHistoryMessage(role: m.role == .user ? "user" : "assistant", text: m.text, provider: m.provider,
                             attachments: m.attachments.map { .init(title: $0.title, text: $0.text, removed: $0.removed) },
                             images: m.images.map(\.name), failure: m.failure, stopped: m.stopped)
        }
        return AIHistoryRecord(version: AIHistoryRecord.currentVersion, id: c.historyID,
                               created: c.historyCreated ?? now, updated: now, provider: c.provider,
                               host: c.historyHost ?? host, title: title(for: c.messages), messages: messages,
                               claudeSession: c.claudeStarted ? c.claudeSession.uuidString.lowercased() : nil,
                               claudeStarted: c.claudeStarted, codexThread: c.codexThread,
                               geminiSession: c.geminiSession)
    }

    /// A saved chat back into the panel. The draft and unsent chips of the
    /// chat it replaces are kept (like a provider switch), and so is that
    /// chat's epoch, so a chip still being masked lands here.
    public static func conversation(from r: AIHistoryRecord, replacing current: AIConversation) -> AIConversation {
        var c = AIConversation(provider: r.provider)
        c.messages = r.messages.map { m in
            AIMessage(role: m.role == "user" ? .user : .assistant, text: m.text, provider: m.provider,
                      attachments: m.attachments.map { AIAttachment(title: $0.title, text: $0.text, removed: $0.removed) },
                      images: m.images.map { AIImageAttachment(pngData: Data(), name: $0) },
                      failure: m.failure, stopped: m.stopped)
        }
        if let s = r.claudeSession, let id = UUID(uuidString: s), r.claudeStarted {
            c.claudeSession = id
            c.claudeStarted = true
        }
        c.codexThread = r.codexThread
        c.geminiSession = r.geminiSession
        c.historyID = r.id
        c.historyCreated = r.created
        c.historyHost = r.host
        c.resumedFromHistory = true
        c.draft = current.draft
        c.pending = current.pending
        c.pendingImages = current.pendingImages
        c.epoch = current.epoch
        c.attachMark = current.attachMark
        return c
    }

    /// The list's line: the first question's first line, else the first
    /// attachment's title.
    public static func title(for messages: [AIMessage]) -> String {
        for m in messages where m.role == .user {
            let line = m.text.split(whereSeparator: \.isNewline).lazy
                .map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
            if let line { return clipped(line) }
            if let a = m.attachments.first { return clipped(a.title) }
            if !m.images.isEmpty { return String(localized: "Image") }
        }
        return String(localized: "Untitled")
    }

    static func clipped(_ s: String) -> String {
        s.count <= titleLimit ? s : String(s.prefix(titleLimit - 1)) + "…"
    }

    public static func entry(_ r: AIHistoryRecord) -> AIHistoryEntry {
        AIHistoryEntry(id: r.id, title: r.title, host: r.host, provider: r.provider, updated: r.updated)
    }

    // MARK: Resume, or a fresh session

    /// A reopened chat whose resumed turn failed before any answer (the CLI
    /// no longer has that session — Gemini's lives under a run folder that is
    /// gone): send it once more on a fresh session. Not after Stop, not after
    /// an answer started, and only once (the flag is cleared by the retry).
    public static func shouldRetryFresh(_ c: AIConversation, ending: AIRunEnding) -> Bool {
        guard c.resumedFromHistory, c.historyContext == nil else { return false }
        switch ending {
        case .aborted, .failed: break
        case .completed, .cancelled: return false
        }
        guard let last = c.messages.last, last.role == .assistant, last.text.isEmpty,
              c.messages.count >= 2, c.messages[c.messages.count - 2].role == .user else { return false }
        return true
    }

    /// The failed turn taken back into the composer, every CLI session id
    /// dropped and the earlier turns ready as context for the next send.
    public static func rewoundForFreshRetry(_ c: AIConversation) -> AIConversation {
        var c = c
        guard c.messages.count >= 2 else { return c }
        c.messages.removeLast()
        let question = c.messages.removeLast()
        c.draft = question.text
        c.pending = question.attachments
        c.pendingImages = question.images.filter { !$0.pngData.isEmpty }
        c.claudeSession = UUID()
        c.claudeStarted = false
        c.codexThread = nil
        c.geminiSession = nil
        c.resumedFromHistory = false
        c.historyContext = context(for: c.messages)
        c.running = false
        return c
    }

    /// The earlier turns as plain text (its newest `contextLimit` characters).
    public static func context(for messages: [AIMessage], limit: Int = contextLimit) -> String? {
        guard !messages.isEmpty else { return nil }
        var parts: [String] = []
        for m in messages {
            var block = (m.role == .user ? "User: " : "Assistant: ") + m.text
            for a in m.attachments { block += "\n[\(a.title)]\n" + a.text }
            parts.append(block)
        }
        var text = parts.joined(separator: "\n\n")
        if text.count > limit { text = "…" + String(text.suffix(limit)) }
        return "Earlier in this conversation (reopened from history; the previous session is not available):\n\n"
            + text + "\n\n---\n\n"
    }

    // MARK: Files

    public static func fileName(_ id: UUID) -> String { id.uuidString.lowercased() + ".json" }

    /// Only `<uuid>.json` is ours; anything else in the folder is left alone.
    public static func id(fromFileName name: String) -> UUID? {
        guard name.hasSuffix(".json") else { return nil }
        return UUID(uuidString: String(name.dropLast(5)))
    }

    /// Which files go when there are more than `cap`: the oldest by date
    /// (ties: by name, so the same files go on every Mac and every run).
    public static func overflow(_ files: [(name: String, date: Date)], cap: Int = cap) -> [String] {
        guard files.count > cap else { return [] }
        let sorted = files.sorted { $0.date != $1.date ? $0.date > $1.date : $0.name < $1.name }
        return sorted.dropFirst(max(cap, 0)).map(\.name)
    }

    public static func encode(_ r: AIHistoryRecord) throws -> Data {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        return try e.encode(r)
    }

    /// nil for anything unreadable or from a NEWER format (skipped in the
    /// list, never deleted or rewritten by this build).
    public static func decode(_ data: Data) -> AIHistoryRecord? {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        guard let r = try? d.decode(AIHistoryRecord.self, from: data),
              r.version <= AIHistoryRecord.currentVersion else { return nil }
        return r
    }

    /// Newest first.
    public static func sorted(_ entries: [AIHistoryEntry]) -> [AIHistoryEntry] {
        entries.sorted { $0.updated != $1.updated ? $0.updated > $1.updated : $0.id.uuidString < $1.id.uuidString }
    }
}

/// The folder. Every call runs on its own serial queue (writes never block
/// main); the callbacks come back on main.
public nonisolated final class AIHistoryStore: @unchecked Sendable {
    public let directory: URL
    private let queue = DispatchQueue(label: "SheepTerm.AIHistory")

    public init(directory: URL) { self.directory = directory }

    public static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("SheepTerm", isDirectory: true)
            .appendingPathComponent("ai-history", isDirectory: true)
    }

    // Synchronous forms (the harness, and the queue below).

    public func saveNow(_ r: AIHistoryRecord, cap: Int = AIHistory.cap) {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            let url = directory.appendingPathComponent(AIHistory.fileName(r.id))
            try AIHistory.encode(r).write(to: url, options: [.atomic])
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            return
        }
        trimNow(cap: cap)
    }

    public func trimNow(cap: Int = AIHistory.cap) {
        let files = ownFiles().map { (name: $0.lastPathComponent, date: Self.modified($0)) }
        for name in AIHistory.overflow(files, cap: cap) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    public func listNow() -> [AIHistoryEntry] {
        AIHistory.sorted(ownFiles().compactMap { url in
            (try? Data(contentsOf: url)).flatMap(AIHistory.decode).map(AIHistory.entry)
        })
    }

    public func loadNow(_ id: UUID) -> AIHistoryRecord? {
        (try? Data(contentsOf: directory.appendingPathComponent(AIHistory.fileName(id)))).flatMap(AIHistory.decode)
    }

    public func deleteNow(_ id: UUID) {
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(AIHistory.fileName(id)))
    }

    /// Only our own `<uuid>.json` files; anything else stays.
    public func deleteAllNow() {
        for url in ownFiles() { try? FileManager.default.removeItem(at: url) }
    }

    private func ownFiles() -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { AIHistory.id(fromFileName: $0) != nil }.map { directory.appendingPathComponent($0) }
    }

    private static func modified(_ url: URL) -> Date {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date) ?? .distantPast
    }

    // Queued forms (the app).

    public func save(_ r: AIHistoryRecord) { queue.async { self.saveNow(r) } }

    public func list(_ done: @escaping @MainActor @Sendable ([AIHistoryEntry]) -> Void) {
        queue.async {
            let entries = self.listNow()
            DispatchQueue.main.async { MainActor.assumeIsolated { done(entries) } }
        }
    }

    public func load(_ id: UUID, _ done: @escaping @MainActor @Sendable (AIHistoryRecord?) -> Void) {
        queue.async {
            let r = self.loadNow(id)
            DispatchQueue.main.async { MainActor.assumeIsolated { done(r) } }
        }
    }

    public func delete(_ id: UUID, then done: @escaping @MainActor @Sendable () -> Void) {
        queue.async {
            self.deleteNow(id)
            DispatchQueue.main.async { MainActor.assumeIsolated { done() } }
        }
    }

    public func deleteAll(then done: @escaping @MainActor @Sendable () -> Void) {
        queue.async {
            self.deleteAllNow()
            DispatchQueue.main.async { MainActor.assumeIsolated { done() } }
        }
    }
}
