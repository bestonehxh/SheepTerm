import Foundation
import UniformTypeIdentifiers

/// Add Hosts ▸ the preview beside the grid (6.1 (17), Design/workspaces/
/// PLAN.md round 4): the group the batch goes to, as the sidebar will show
/// it once Add is pressed — its subgroups (the ones that exist drawn dim),
/// the new hosts filed into them by their Subgroup cell, and a warning on a
/// row that would not land as it reads. Pure: rows and the store's groups
/// in, a tree out; the sheet draws it and turns a drop into the row's new
/// Subgroup cell, so the grid stays the one thing that is saved.
///
/// The hosts themselves are made here too (`rows`), once, for the preview,
/// the number on the button and Add (6.2 (31)): each had its own reading of
/// a row, and the preview promised hosts Add then left out.
///
/// Filing follows the store's rule (`GroupTree.fileLabels`): a path step
/// joins an existing subgroup of that name (case and spacing folded), and a
/// path deeper than the user may make stops at the deepest level allowed.
@MainActor enum AddHostsPreview {
    /// Whether a key (its characters) does something in a cell: text, Return,
    /// Tab, Delete, ⌘V (`characters` is Latin under ⌘ in a Thai layout too).
    /// Escape, the arrows and every other ⌘ or ⌃ key do not. An accent waiting
    /// for its letter has no characters yet.
    static func typesInCell(_ characters: String, command: Bool, control: Bool) -> Bool {
        if command || control { return command && !control && characters.lowercased() == "v" }
        guard let first = characters.unicodeScalars.first?.value else { return true }
        return first != 0x1B && (!(0xF700...0xF8FF).contains(first) || first == 0xF728)
    }

    /// A row of the grid with its login decided (`AddHostsSheet.resolved`).
    struct Draft {
        var id = UUID()
        var name = ""
        var address = ""
        /// The Subgroup cell.
        var section = ""
        var type: HostType = .ssh
        var credentialID: UUID?
        var credentialUsername: String?
        /// A Credential cell's text that names no saved credential.
        var typedUsername = ""
    }

    struct Row: Equatable {
        var id: UUID
        /// What the preview calls it.
        var name: String
        /// The host Add saves, cleaned as the store keeps it. nil = the row
        /// makes none, and `problem` says why.
        var host: Host?
        /// The host as it was written — for the report on what was corrected.
        var raw: Host?
        var problem: Warning?
        /// The path below the batch's group it is filed under ("" = the group itself).
        var section: String
    }

    enum Warning: Equatable {
        /// Skipped at Add: nothing in it a host can be made of.
        case invalid
        /// Skipped at Add: a console lives in Recent, never in a group.
        case console
        /// Already saved in this group (the same connection).
        case alreadySaved
        /// Twice in this batch.
        case repeated
        /// Its path goes deeper than a subgroup may be made: filed higher.
        case tooDeep

        /// Add leaves the row out.
        var skips: Bool { self != .tooDeep }
    }

    final class Node: Identifiable {
        let id: String
        let name: String
        /// Typed path below the batch's group ("Bldg 1/Floor 2"); "" = the group itself.
        let path: String
        /// The names above it and its own, below the batch's group: a name
        /// may hold the "/" its path is written with.
        let names: [String]
        /// A subgroup that exists already (drawn dim) or one Add will make.
        let exists: Bool
        let depth: Int
        var children: [Node] = []
        var rows: [(row: Row, warning: Warning?)] = []
        init(id: String, name: String, exists: Bool, depth: Int) {
            self.id = id; self.name = name; self.exists = exists; self.depth = depth
            path = ""; names = []
        }
        init(id: String, name: String, exists: Bool, in parent: Node) {
            self.id = id; self.name = name; self.exists = exists; depth = parent.depth + 1
            path = parent.path.isEmpty ? name : parent.path + String(GroupTree.separator) + name
            names = parent.names + [name]
        }
        /// New hosts in it and below: what Add puts there.
        var count: Int {
            rows.reduce(0) { $0 + ($1.warning?.skips == true ? 0 : 1) } + children.reduce(0) { $0 + $1.count }
        }
        /// This node and everything below it, top down.
        var flattened: [Node] { [self] + children.flatMap(\.flattened) }
        /// Each row's warning, for the grid.
        var warnings: [UUID: Warning] {
            var out: [UUID: Warning] = [:]
            for node in flattened { for entry in node.rows { if let warning = entry.warning { out[entry.row.id] = warning } } }
            return out
        }
    }

    /// The rows that name a target, each as the host it makes. A row with a
    /// name and no address is someone still typing: not one of them.
    static func rows(_ drafts: [Draft], noLog: Bool = false) -> [Row] {
        let drafts = drafts.filter { !$0.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let raw = drafts.map { draft in
            BulkHostParser.makeHost(name: draft.name, address: draft.address, credentialID: draft.credentialID,
                                    credentialUsername: draft.credentialUsername, pastedUsername: draft.typedUsername,
                                    section: draft.section, noLog: noLog, type: draft.type)
        }
        // The pass an import or a restore gets: a name is shortened, a control
        // character is stripped, nothing is dropped. Before anything is
        // compared, because that is when two rows can BECOME one connection.
        var hosts = raw.compactMap { $0 }
        _ = ConfigurationHygiene.sanitize(&hosts, paths: true)
        var next = hosts.makeIterator()
        return zip(drafts, raw).map { draft, raw in
            let host = raw == nil ? nil : next.next()
            return Row(id: draft.id, name: host?.name ?? (draft.name.isEmpty ? draft.address : draft.name), host: host, raw: raw,
                       problem: host != nil ? nil : draft.type == .serial ? .console : .invalid,
                       section: ConfigurationHygiene.cleanedPath(draft.section))
        }
    }

    /// The rows as they were last made. A keystroke changes one of them, and
    /// making 2,000 hosts again for it cost a tenth of a second (6.2 (31)):
    /// only a row that reads differently is made anew, or all of them when
    /// what they share (`context`: the credentials, the Default) changed.
    final class RowMemo<Source: Identifiable & Equatable, Context: Equatable> where Source.ID == UUID {
        private var context: Context?
        private var last: [UUID: (source: Source, row: Row?)] = [:]

        func rows(_ sources: [Source], context: Context, make: ([Source]) -> [Row]) -> [Row] {
            if self.context != context { last = [:] }
            self.context = context
            let changed = sources.filter { last[$0.id]?.source != $0 }
            let made = Dictionary(make(changed).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for source in changed { last[source.id] = (source, made[source.id]) }
            // Rows taken out of the grid are not kept.
            if last.count > sources.count {
                let there = Set(sources.map(\.id))
                last = last.filter { there.contains($0.key) }
            }
            return sources.compactMap { last[$0.id]?.row }
        }
    }

    /// The tree for a batch into `root` (nil = a new group named `newName`).
    static func tree(rows: [Row], root: UUID?, newName: String, groups: [HostGroup]) -> Node {
        let index = GroupTree.Index(groups)
        let home = root.flatMap { index.positions[$0] }.map { groups[$0] }
        let top = Node(id: "root", name: home?.name ?? newName, exists: home != nil, depth: home.map { index.depth(of: $0.id) } ?? 1)
        // The subgroups that exist, in tree order, each under its parent, and
        // the connections saved in them.
        var byGroup: [UUID: Node] = [:]
        var groupOf: [String: UUID] = [:]
        var saved = Set<String>()
        if let home {
            byGroup[home.id] = top
            groupOf[top.id] = home.id
            for id in GroupTree.subtreeIDs(of: home.id, in: groups) {
                guard let group = index.positions[id].map({ groups[$0] }) else { continue }
                saved.formUnion(group.hosts.map(\.connectionKey))
                guard id != home.id, let parent = group.parentID.flatMap({ byGroup[$0] }) else { continue }
                let node = Node(id: "g-\(id.uuidString)", name: group.name, exists: true, in: parent)
                parent.children.append(node)
                byGroup[id] = node
                groupOf[node.id] = id
            }
        }
        // Which rows Add writes: each connection once, and not what the group
        // has already. The store's own identity (`Host.connectionKey`), so
        // admin@x and root@x are two hosts.
        var seen = Set<String>()
        var warnings = rows.map { row -> Warning? in
            guard let key = row.host?.connectionKey else { return row.problem ?? .invalid }
            if saved.contains(key) { return .alreadySaved }
            return seen.insert(key).inserted ? nil : .repeated
        }
        // A step takes the subgroup the STORE takes (`GroupTree.nextStep`, the
        // reading `fileLabels` uses: of two siblings that read the same, the
        // first); else one this batch made already; else it is made — for a
        // row that is written. The others stand where the path leads so far.
        let existing = GroupTree.childrenByKey(groups)
        let isWritten = warnings.map { $0 == nil }
        var made: [String: [String: Node]] = [:]
        var places = [Node](repeating: top, count: rows.count)
        for written in [true, false] {
            for at in rows.indices where isWritten[at] == written {
                var node = top
                var rest = GroupTree.pieces(rows[at].section)
                while let step = GroupTree.nextStep(&rest, in: groupOf[node.id].flatMap { existing[$0] }) {
                    if let known = step.child.flatMap({ byGroup[$0] }) ?? made[node.id]?[step.key] { node = known; continue }
                    guard written else { break }
                    guard node.depth < GroupTree.userDepth else { warnings[at] = .tooDeep; break }
                    let fresh = Node(id: "\(node.id)/\(step.key)", name: step.name, exists: false, in: node)
                    node.children.append(fresh)
                    made[node.id, default: [:]][step.key] = fresh
                    node = fresh
                }
                places[at] = node
            }
        }
        for at in rows.indices { places[at].rows.append((rows[at], warnings[at])) }
        return top
    }
}

/// A row of the preview while it is dragged. A type of its own: as plain text
/// a cell being edited took the drop and got the row's id typed into it.
nonisolated enum AddHostsDrag {
    static let type = UTType(exportedAs: "com.bestchaan.sheepterm.add-hosts-row", conformingTo: .data)

    static func provider(for row: UUID) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .all) { done in
            done(Data(row.uuidString.utf8), nil)
            return nil
        }
        return provider
    }

    /// The row a drop carries, on the main actor; false = none.
    static func row(in providers: [NSItemProvider], _ take: @escaping @MainActor @Sendable (UUID) -> Void) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(type.identifier) }) else { return false }
        _ = provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, _ in
            guard let data, let id = UUID(uuidString: String(decoding: data, as: UTF8.self)) else { return }
            DispatchQueue.main.async { take(id) }
        }
        return true
    }
}
