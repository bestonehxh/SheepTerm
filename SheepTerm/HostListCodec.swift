import Foundation

/// Import and export of saved hosts (6.0 (57), the user: "JSON, CSV and
/// OpenSSH ~/.ssh/config"). Pure text in, text out — the harness checks it
/// (`Tests/tests/HostListCodecTests.swift`).
///
/// Never a secret: no password, no key, no credential id goes out — only
/// what `ssh` itself would need (name, address, port, user) and where the
/// host sits (its group path, its type, its jump host). An import lands in
/// Add Hosts as rows to look over first, through the very parser a paste
/// uses (`sheetText`), so nothing is saved until the user presses Add.
/// `~/.ssh/config` is never read on its own (CLAUDE.md): only a file the
/// user picks.
nonisolated enum HostListCodec {
    struct Entry: Equatable, Sendable {
        var name: String
        var address: String
        var port: Int = 22
        var user: String = ""
        /// `HostType.rawValue` — "ssh", "server", "jump" …
        var type: String = "ssh"
        /// "Parent/Child"; "" = top level.
        var group: String = ""
        /// A saved host's name or user@host[:port]; nil = direct.
        var jump: String? = nil
        /// Export only, never written to a file: the saved host this entry
        /// is, and the saved bastion it goes through — so an ssh config's
        /// ProxyJump names the very block its bastion got (Fable round 10).
        var id: UUID? = nil
        var jumpID: UUID? = nil
    }

    enum Format: String, CaseIterable, Identifiable, Sendable {
        case json, csv, sshConfig
        var id: String { rawValue }
        var label: String {
            switch self {
            case .json: "JSON"
            case .csv: "CSV"
            case .sshConfig: "OpenSSH config"
            }
        }
        var fileName: String {
            switch self {
            case .json: "SheepTerm Hosts.json"
            case .csv: "SheepTerm Hosts.csv"
            case .sshConfig: "config"
            }
        }
    }

    // MARK: Export

    /// Every saved host Add Hosts can read back (SSH with its Jump Servers and
    /// labels, Telnet, Web, RDP, VNC), in sidebar order. `username`: the
    /// host's own, else its credential's — a name is not a secret; the
    /// password it unlocks never leaves the Keychain.
    @MainActor static func entries(groups: [HostGroup], username: (Host) -> String) -> [Entry] {
        let all = groups.flatMap(\.hosts)
        return GroupTree.preorder(groups).flatMap { group, _ -> [Entry] in
            let path = GroupTree.path(of: group.id, in: groups).joined(separator: "/")
            return group.hosts.filter { exports($0.kind) }.map { host in
                var entry = Entry(name: host.name, address: host.address, port: host.port, user: username(host),
                                  type: host.hostType?.rawValue ?? "ssh", group: path, id: host.id)
                guard host.kind == .ssh else { return entry }
                switch JumpTarget.resolve(host: host, saved: all, groups: groups) {
                case .saved(let bastion): entry.jump = bastion.name; entry.jumpID = bastion.id
                case .spec(let bastion):
                    // A typed list (6.1 (34)) goes out whole, hop by hop.
                    let hops = host.jumpSpecValue.flatMap(JumpTarget.parseChain) ?? [bastion]
                    entry.jump = hops.map { target(Entry(name: "", address: $0.address, port: $0.port, user: $0.username)) }.joined(separator: ",")
                case .none, .invalid: break
                }
                return entry
            }
        }
    }

    static func exports(_ kind: ConnectionKind) -> Bool {
        switch kind {
        case .ssh, .telnet, .web, .rdp, .vnc: return true
        // A console is not filed in a group; This Mac and saved splits are not hosts to connect to.
        case .serial, .local, .split, .unsupported: return false
        }
    }

    /// The entries an OpenSSH config has no place for.
    static func notInSSHConfig(_ entries: [Entry]) -> Int { entries.count { kind($0) != .ssh } }

    private static func kind(_ e: Entry) -> ConnectionKind { HostType(rawValue: e.type)?.kind ?? .ssh }

    static func export(_ entries: [Entry], as format: Format) -> String {
        switch format {
        case .json: json(entries)
        case .csv: csv(entries)
        case .sshConfig: sshConfig(entries)
        }
    }

    static func json(_ entries: [Entry]) -> String {
        let list: [[String: Any]] = entries.map { e in
            var object: [String: Any] = ["name": e.name, "host": e.address, "port": e.port, "type": e.type]
            if kind(e).isRemoteDesktop { object["host"] = desktopLink(e, user: false) }
            // A web host's port is in its URL.
            if kind(e) == .web { object["port"] = nil }
            if !e.user.isEmpty { object["user"] = e.user }
            if !e.group.isEmpty { object["group"] = e.group }
            if let jump = e.jump, !jump.isEmpty { object["jump"] = jump }
            return object
        }
        let data = (try? JSONSerialization.data(withJSONObject: list, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data("[]".utf8)
        return (String(data: data, encoding: .utf8) ?? "[]") + "\n"
    }

    /// The columns Add Hosts reads back (`BulkHostParser.headingColumns`):
    /// the user and port ride in the Host cell as user@host:port.
    static func csv(_ entries: [Entry]) -> String {
        func field(_ s: String) -> String {
            // A row that starts with "#" would be a comment.
            s.hasPrefix("#") || s.contains(where: { $0 == "," || $0 == "\"" || $0.isNewline }) ? "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : s
        }
        var lines = ["Name,Host / IP,Group,Type"]
        for e in entries.map(cellSafe) { lines.append([e.name, kind(e).isRemoteDesktop ? desktopLink(e, user: true) : target(e), e.group, e.type].map(field).joined(separator: ",")) }
        return lines.joined(separator: "\n") + "\n"
    }

    /// `Host <alias>` blocks; the alias is the name with what ssh would not
    /// take (spaces, wildcards) turned into "-". SSH hosts only.
    static func sshConfig(_ all: [Entry]) -> String {
        let entries = all.filter { kind($0) == .ssh }
        var out = ["# Exported from SheepTerm — no passwords or keys."]
        // First every block's alias, then the blocks: a ProxyJump to a saved
        // bastion names the alias THAT block got, "-2" and all.
        var taken = Set<String>()
        var aliases: [String] = []
        var aliasOfID: [UUID: String] = [:]
        for e in entries {
            var alias = alias(for: e.name.isEmpty ? e.address : e.name)
            if taken.contains(alias.lowercased()) {
                var n = 2
                while taken.contains("\(alias)-\(n)".lowercased()) { n += 1 }
                alias = "\(alias)-\(n)"
            }
            taken.insert(alias.lowercased())
            aliases.append(alias)
            if let id = e.id { aliasOfID[id] = alias }
        }
        for (e, alias) in zip(entries, aliases) {
            out.append("")
            out.append("Host \(alias)")
            out.append("    HostName \(quoted(e.address))")
            if !e.user.isEmpty { out.append("    User \(quoted(e.user))") }
            if e.port != 22 { out.append("    Port \(e.port)") }
            if let jump = e.jump, !jump.isEmpty {
                // A saved bastion by its block's alias; a typed one as typed.
                let hop = e.jumpID.flatMap { aliasOfID[$0] } ?? (e.jumpID == nil ? jump : self.alias(for: jump))
                out.append("    ProxyJump \(quoted(hop))")
            }
        }
        return out.joined(separator: "\n") + "\n"
    }

    /// A value ssh reads whole: in double quotes when it holds a space, a
    /// "#", a quote of either kind or a backslash (a user "john doe" unquoted
    /// made ssh refuse the file; so did "o'brien" — ssh quotes with ' too —
    /// and a bare "dom\user" reached ssh as "domuser"-ish; Fable round 13).
    static func quoted(_ value: String) -> String {
        let clean = value.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        guard clean.contains(where: { $0.isWhitespace || $0 == "#" || $0 == "\"" || $0 == "'" || $0 == "\\" }) else { return clean }
        // ssh reads \" inside quotes as a quote (Fable round 11): kept exact.
        return "\"" + clean.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static func alias(for name: String) -> String {
        let allowed: (Character) -> Bool = { $0.isLetter || $0.isNumber || "-_.".contains($0) }
        let mapped = String(name.trimmingCharacters(in: .whitespaces).map { allowed($0) ? $0 : "-" })
        let squeezed = mapped.split(separator: "-", omittingEmptySubsequences: true).joined(separator: "-")
        return squeezed.isEmpty ? "host" : squeezed
    }

    /// An RDP or VNC host in a file: `rdp://admin@[10.0.0.5]:3389/`. Builds
    /// up to 6.2 (15) do not know these types and read the row as SSH; the
    /// closing "/" after the port makes them refuse it (skipped, and said so)
    /// instead of saving a wrong SSH host. In JSON they put brackets round an
    /// address with ":" in it, so the host needs its own. `user`: the CSV has
    /// no other place for it; one a link cannot hold is left out.
    private static func desktopLink(_ e: Entry, user: Bool) -> String {
        let host = e.address.hasPrefix("[") ? e.address : "[\(e.address)]"
        // What would end the user in a link is escaped (`DesktopPlan.parse` reads it).
        let escaped = e.user.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "%/:?#").inverted) ?? ""
        let name = user && !escaped.isEmpty && !e.user.contains(where: \.isWhitespace) ? escaped + "@" : ""
        // Under 100, `:80` would be a VNC display.
        return "\(e.type)://\(name)\(host)\(e.type == "vnc" && e.port < 100 ? "::" : ":")\(e.port)/"
    }

    /// The parts of an `rdp://` / `vnc://` link in a JSON file's host field, its login taken out.
    private static func desktopParts(_ text: String) -> (type: String, address: String, port: Int?)? {
        guard let end = text.range(of: "://"), let kind = HostType(rawValue: text[..<end.lowerBound].lowercased())?.kind,
              kind.isRemoteDesktop else { return nil }
        var rest = String(text[end.upperBound...].prefix { $0 != "/" && $0 != "?" && $0 != "#" })
        var port: Int?
        if ConnectParser.typedPort(rest), let colon = rest.lastIndex(of: ":"), let n = Int(rest[rest.index(after: colon)...]) {
            port = kind.port(typed: n, in: rest)
            rest = String(rest[..<colon])
            if rest.hasSuffix("]:") { rest.removeLast() }
        }
        if rest.hasPrefix("["), rest.hasSuffix("]") { rest = String(rest.dropFirst().dropLast()) }
        // `kvm::5901` without brackets is neither a name nor IPv6: refused, not saved as an address.
        if rest.contains(":"), !ConnectParser.looksLikeIPv6(rest) { return nil }
        return rest.isEmpty ? nil : (kind.rawValue, rest, port)
    }

    /// The Host cell has no place for a user with a space (`John Doe`): the
    /// host goes without it, not left out. A web address encodes it.
    private static func cellSafe(_ e: Entry) -> Entry {
        guard !WebAddress.hasWebScheme(e.address), e.user.contains(where: \.isWhitespace) else { return e }
        var e = e
        e.user = ""
        return e
    }

    /// A JSON file's host field without the login in it: the address, and the
    /// user. A password there is never kept. `kvm`, `bob@10.0.0.1`,
    /// `https://bob:pw@nas/x`, `ssh://bob@sw`.
    private static func withoutLogin(_ text: String, web: Bool) -> (address: String, user: String) {
        let start = WebAddress.hasScheme(text) ? text.range(of: "://")!.upperBound : text.startIndex
        // `https:///bob:pw@nas`, `//bob:pw@nas`: slashes too many are no part of the user.
        if text[start...].hasPrefix("/") { return withoutLogin(String(text[..<start]) + String(text[start...].drop { $0 == "/" }), web: web) }
        // No page, no link: a query is not kept (`kvm?VncPassword=…`).
        if !web, start == text.startIndex, let mark = WebAddress.queryStart(text[...]) {
            let host = text[..<mark]
            return withoutLogin(String(host.hasSuffix("/") ? host.dropLast() : host), web: false)
        }
        // Only a link or a web page has a path, a query or a fragment.
        let end = web || start > text.startIndex ? WebAddress.authorityEnd(text[start...], web: web, path: !kindOfLink(text).isRemoteDesktop) : text.endIndex
        guard let at = text[start..<end].lastIndex(of: "@") else { return (text, "") }
        // `ssh://bob;fingerprint=…@sw`: a parameter is no part of the user.
        let ssh = text[..<start].lowercased() == "ssh://"
        let user = String(text[start..<at].prefix { $0 != ":" && !(ssh && $0 == ";") })
        return (String(text[..<start]) + String(text[text.index(after: at)...]), start == text.startIndex ? user : user.removingPercentEncoding ?? user)
    }

    /// An rdp:// / vnc:// link that `desktopParts` refused stays refused.
    private static func kindOfLink(_ text: String) -> ConnectionKind {
        text.range(of: "://").flatMap { HostType(rawValue: text[..<$0.lowerBound].lowercased())?.kind } ?? .ssh
    }

    /// `ssh://sw/` with the port given beside it: `ssh://sw:2222/`. The
    /// link's own port wins.
    private static func link(_ text: String, port: Int) -> String {
        guard let start = text.range(of: "://")?.upperBound else { return text }
        let end = text[start...].firstIndex { $0 == "/" || $0 == "?" || $0 == "#" } ?? text.endIndex
        let authority = String(text[start..<end])
        guard !authority.isEmpty, !ConnectParser.typedPort(authority) else { return text }
        let host = authority.lastIndex(of: "@").map { authority.index(after: $0) } ?? authority.startIndex
        let bare = authority[host...].contains(":") && !authority[host...].hasPrefix("[")
        let whole = bare ? "\(authority[..<host])[\(authority[host...])]" : authority
        return "\(text[..<start])\(whole):\(port)\(text[end...])"
    }

    /// user@host:port as Add Hosts writes it; an IPv6 address in brackets.
    static func target(_ e: Entry) -> String {
        if let scheme = e.address.range(of: "://"), WebAddress.hasScheme(e.address) {
            // Escaped, as a link has it. A telnet:// link takes no user.
            guard !e.user.isEmpty, !e.address.lowercased().hasPrefix("telnet://"), !e.address[scheme.upperBound...].prefix(while: { $0 != "/" }).contains("@"),
                  let user = e.user.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._"))) else { return e.address }
            return e.address[..<scheme.upperBound] + user + "@" + e.address[scheme.upperBound...]
        }
        var user = e.user.isEmpty ? "" : e.user + "@"
        // `b?x=1@sw` would be read as a query: a link instead, the user escaped.
        if WebAddress.queryStart(e.user[...]) != nil {
            let name = e.user.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._"))) ?? ""
            // Server and Jump are ssh; a telnet link takes no user.
            let kind = HostType(rawValue: e.type)?.kind ?? .ssh
            user = kind == .telnet ? "" : (kind.isRemoteDesktop ? kind.rawValue : "ssh") + "://\(name)@"
        }
        // An ssh link is unescaped whole: a zone's "%" (`fe80::1%12`) too.
        let address = user.hasPrefix("ssh://") ? e.address.replacingOccurrences(of: "%", with: "%25") : e.address
        // A port written in the address is read by the cell itself.
        if ConnectParser.typedPort(e.address) { return e.address.contains("@") ? e.address : user + address }
        let host = e.address.contains(":") && ConnectParser.looksLikeIPv6(e.address) ? "[\(address)]" : address
        if let kind = HostType(rawValue: e.type)?.kind, kind.isRemoteDesktop {
            // Under 100, `host:80` would be a VNC display.
            if kind == .vnc, e.port < 100 { return user + (host.hasPrefix("[") ? host : "[\(host)]") + "::\(e.port)" }
            return user + host + (e.port == kind.defaultPort ? "" : ":\(e.port)")
        }
        return user + host + (e.port == (e.type == "telnet" ? Host.defaultTelnetPort : 22) || e.port <= 0 ? "" : ":\(e.port)")
    }

    // MARK: Import

    /// JSON when it starts like JSON, an ssh config when it has `Host` blocks,
    /// else the CSV / pasted-table path Add Hosts already has.
    @MainActor static func detect(_ text: String) -> Format {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // "[" alone is not JSON: a CSV can start with "[2001:db8::1]:22".
        if (trimmed.hasPrefix("[") || trimmed.hasPrefix("{")), entries(fromJSON: trimmed) != nil { return .json }
        // A table with its header is no ssh config, whatever its hosts are
        // called ("Host Server 1", "User Switch 1").
        if let columns = BulkHostParser.block(from: text).columns, columns.count > 1 { return .csv }
        // `scan`, not `keyword`: a Host line with an unclosed quote is still a
        // Host line — the file goes the ssh-config way and is refused with its
        // line number (Fable round 17).
        let keys = Set(text.split(whereSeparator: \.isNewline).compactMap { line in
            scan(String(line))?.key
        })
        return keys.contains("host") && !keys.isDisjoint(with: ["hostname", "user", "port", "proxyjump", "identityfile"]) ? .sshConfig : .csv
    }

    /// An array of objects, or `{"hosts": [...]}`. Keys in any case:
    /// name/label/alias, host/hostname/address/ip, port, user/username,
    /// type/kind, group/folder/path, jump/proxyjump. nil = not that shape.
    static func entries(fromJSON text: String) -> [Entry]? {
        guard let data = text.data(using: .utf8), let root = try? JSONSerialization.jsonObject(with: data) else { return nil }
        let list: [Any]
        if let array = root as? [Any] { list = array }
        else if let object = root as? [String: Any], let hosts = object.first(where: { $0.key.lowercased() == "hosts" })?.value as? [Any] { list = hosts }
        else { return nil }
        return list.compactMap { item -> Entry? in
            guard let raw = item as? [String: Any] else { return nil }
            var object: [String: Any] = [:]
            for (key, value) in raw { object[key.lowercased()] = value }
            func text(_ keys: [String]) -> String? {
                for key in keys {
                    if let s = object[key] as? String, !s.trimmingCharacters(in: .whitespaces).isEmpty { return s.trimmingCharacters(in: .whitespaces) }
                    if let n = object[key] as? NSNumber { return n.stringValue }
                }
                return nil
            }
            guard let address = text(["host", "hostname", "address", "ip"]) else { return nil }
            let type = text(["type", "kind"]).flatMap { HostType(word: $0) } ?? .ssh
            let web = WebAddress.hasWebScheme(address) || type == .web && !WebAddress.hasScheme(address)
            let bare = withoutLogin(address, web: web)
            var entry = Entry(name: text(["name", "label", "alias"]) ?? bare.address, address: bare.address)
            let port = text(["port"]).flatMap(Int.init).flatMap { (1...65535).contains($0) ? $0 : nil }
            // The login in the address is the host's own; for a web page the
            // one given beside it is.
            let given = text(["user", "username"]) ?? ""
            entry.user = bare.user.isEmpty || web && !given.isEmpty ? given : bare.user
            entry.type = type.rawValue
            let link = desktopParts(bare.address)
            if let link {
                entry.type = link.type
                entry.address = link.address
                if entry.name == bare.address { entry.name = link.address }
            }
            entry.port = link?.port ?? port ?? kind(entry).defaultPort
            // Type web with a bare address: https, as Add Hosts reads it.
            if kind(entry) == .web, !WebAddress.hasScheme(entry.address) {
                entry.address = "https://" + (ConnectParser.looksLikeIPv6(entry.address) && !ConnectParser.typedPort(entry.address) && entry.address.contains(":") ? "[\(entry.address)]" : entry.address)
            }
            // A web address keeps its port in the URL: one given beside it goes there.
            if WebAddress.hasWebScheme(entry.address) {
                if let port, var url = URLComponents(string: entry.address), url.port == nil, port != (url.scheme?.lowercased() == "http" ? 80 : 443) {
                    url.port = port
                    entry.address = url.string ?? entry.address
                }
            } else if !kindOfLink(entry.address).isRemoteDesktop, let port, WebAddress.hasScheme(entry.address) {
                entry.address = Self.link(entry.address, port: port)
            }
            entry.group = text(["group", "folder", "path"]) ?? ""
            entry.jump = text(["jump", "proxyjump"])
            return entry
        }
    }

    /// `Host` blocks of an OpenSSH config. One entry per alias without a
    /// wildcard; `Host *` gives User / Port to entries that set none; `Match`
    /// blocks and `Include` are not followed. `skipped` = wildcard aliases.
    /// File order counts, as in ssh: see `defaults` below. A quote never
    /// closed refuses the whole file, as ssh does — skipping the line moved
    /// its options into the wrong block (Fable round 16); `invalidLine` says
    /// where (1-based).
    static func entries(fromSSHConfig text: String) -> (entries: [Entry], skipped: Int, invalidLine: Int?) {
        struct Block { var aliases: [String]; var options: [String: String] = [:] }
        var blocks: [Block] = []
        var inMatch = false
        for (number, line) in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            guard let read = scan(String(line)) else { continue }
            if read.unclosed { return ([], 0, number + 1) }
            let (key, value) = (read.key, read.value)
            // A keyword with no value — bare, or only quotes — ssh refuses the
            // whole file for ("no argument", "empty argument"); so do we, so
            // nothing after it lands in the block above (Fable rounds 17, 18).
            if value.isEmpty { return ([], 0, number + 1) }
            switch key {
            case "host":
                inMatch = false
                blocks.append(Block(aliases: value.split(whereSeparator: \.isWhitespace).map(String.init)))
            case "match":
                inMatch = true
            default:
                // First value wins, as in ssh; options before any Host apply to all.
                guard !inMatch else { continue }
                if blocks.isEmpty { blocks.append(Block(aliases: ["*"])) }
                if blocks[blocks.count - 1].options[key] == nil { blocks[blocks.count - 1].options[key] = value }
            }
        }
        // ssh's rule: the first value obtained wins, in file order. A `Host *`
        // ABOVE a block beats it; one below only fills what it left unset
        // (Fable round 10). Both sides are built once, in one pass each way —
        // asking every block for its own (filtering all the others) was
        // quadratic: 24,000 hosts held the main thread 4.3 s (review 6.1 (62)).
        // `before[i]` = the `Host *` values above block i, the earliest
        // winning; `after[i]` = those below it, the earliest of them winning.
        var before: [[String: String]] = []
        before.reserveCapacity(blocks.count)
        var above: [String: String] = [:]
        for block in blocks {
            before.append(above)
            if block.aliases.contains("*") {
                for (k, v) in block.options where above[k] == nil { above[k] = v }
            }
        }
        var after = [[String: String]](repeating: [:], count: blocks.count)
        var below: [String: String] = [:]
        for index in blocks.indices.reversed() {
            after[index] = below
            // Walking up: a block higher in the file beats the ones under it.
            if blocks[index].aliases.contains("*") {
                for (k, v) in blocks[index].options { below[k] = v }
            }
        }
        var out: [Entry] = []
        var skipped = 0
        for (index, block) in blocks.enumerated() {
            let before = before[index], after = after[index]
            for alias in block.aliases {
                if alias.contains(where: { "*?!".contains($0) }) {
                    if alias != "*" { skipped += 1 }
                    continue
                }
                func option(_ k: String) -> String? { before[k] ?? block.options[k] ?? after[k] }
                // ssh's two tokens for a HostName: %h the alias, %% a "%".
                let address = option("hostname")?.components(separatedBy: "%%")
                    .map { $0.replacingOccurrences(of: "%h", with: alias) }.joined(separator: "%")
                var entry = Entry(name: alias, address: address ?? alias)
                if let port = option("port").flatMap(Int.init), (1...65535).contains(port) { entry.port = port }
                entry.user = option("user") ?? ""
                // One hop only: the first of a chain.
                if let jump = option("proxyjump"), jump.lowercased() != "none" {
                    entry.jump = jump.split(separator: ",").first.map { String($0).trimmingCharacters(in: .whitespaces) }
                }
                out.append(entry)
            }
        }
        return (out, skipped, nil)
    }

    /// A line ssh refuses for its quotes: one opened and never closed.
    static func hasUnclosedQuote(_ line: String) -> Bool { scan(line)?.unclosed ?? false }

    /// "Keyword value" or "Keyword=value", comments and blank lines nil.
    /// A "#" after whitespace starts a comment — outside quotes only, so a
    /// value this file wrote as "john #1" reads back whole (Fable round 11);
    /// quotes come off and \" inside them is a quote, as in ssh.
    static func keyword(_ line: String) -> (key: String, value: String)? {
        // A quote never closed: ssh refuses the line ("invalid quotes"); so do we (Fable round 15).
        guard let read = scan(line), !read.unclosed, !read.value.isEmpty else { return nil }
        return (read.key, read.value)
    }

    /// The keyword, its value as ssh reads it, and whether a quote was left open.
    private static func scan(_ line: String) -> (key: String, value: String, unclosed: Bool)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return nil }
        // A keyword alone ("Host"): no value — `entries` refuses a bare Host as ssh does (Fable round 17).
        guard let gap = trimmed.firstIndex(where: { $0.isWhitespace || $0 == "=" }) else { return (trimmed.lowercased(), "", false) }
        let key = trimmed[..<gap].lowercased()
        let raw = trimmed[gap...].drop { $0.isWhitespace || $0 == "=" }
        var value = ""
        // The quote that opened, ' or " — ssh takes both (Fable round 14).
        var quote: Character?
        var inQuotes: Bool { quote != nil }
        var previous: Character = " "
        var chars = raw.makeIterator()
        while let c = chars.next() {
            if c == "\\", inQuotes, let next = chars.next() {
                // \" \' and \\ are one character inside quotes (Fable rounds
                // 12, 13); any other backslash stays, as in ssh.
                if next != "\"" && next != "'" && next != "\\" { value.append("\\") }
                value.append(next)
                previous = next
                continue
            }
            if c == "\"" || c == "'" {
                if quote == nil { quote = c; previous = c; continue }
                if quote == c { quote = nil; previous = c; continue }
            }
            if c == "#", !inQuotes, previous.isWhitespace { break }
            value.append(c)
            previous = c
        }
        return (key, value.trimmingCharacters(in: .whitespaces), inQuotes)
    }

    /// Rows for Add Hosts, through the parser a paste uses: a tab-separated
    /// table with its header (Name, Host / IP, Group, Type).
    static func sheetText(_ entries: [Entry]) -> String {
        // One line each, whatever kind of line break is in it. In quotes, a
        // name that starts with "#" is no comment (the reader takes them off).
        func cell(_ s: String) -> String {
            let line = String(s.map { $0 == "\t" || $0.isNewline ? " " : $0 })
            return line.hasPrefix("#") || line.count > 1 && line.hasPrefix("\"") && line.hasSuffix("\"") ? "\"\(line)\"" : line
        }
        var lines = ["Name\tHost / IP\tGroup\tType"]
        for e in entries.map(cellSafe) {
            lines.append([e.name, target(e), e.group, e.type].map(cell).joined(separator: "\t"))
        }
        return lines.joined(separator: "\n")
    }

    /// Add Hosts ▸ Examples ▸ Save Template (6.1 (17), the owner: a form to
    /// fill in): a file with the headings Import accepts and two rows to copy,
    /// opened in Excel / Numbers, filled in and imported back. The CSV uses
    /// only `BulkHostParser.headingColumns` (anything else is refused); a
    /// Group path goes as deep as the user may make subgroups.
    enum Templates {
        static let csv = """
        Name,Host / IP,Type,Credential,Group
        Core-SW1,admin@10.0.0.1,ssh,,Head Office/Building A
        Console-Server,10.0.0.50:2001,telnet,,Lab
        """

        static let json = """
        [
          {"name": "Core-SW1", "host": "10.0.0.1", "port": 22, "user": "admin",
           "type": "ssh", "group": "Head Office/Building A"},
          {"name": "Console-Server", "host": "10.0.0.50", "port": 2001, "type": "telnet", "group": "Lab"}
        ]
        """

        static func text(_ format: Format) -> String? {
            switch format {
            case .csv: csv + "\n"
            case .json: json + "\n"
            case .sshConfig: nil
            }
        }

        static func fileName(_ format: Format) -> String {
            switch format {
            case .csv: "SheepTerm Hosts Template.csv"
            case .json: "SheepTerm Hosts Template.json"
            case .sshConfig: "config"
            }
        }
    }

    /// The Add Hosts examples (6.1 (9)): kept here, beside the reader they
    /// must satisfy, so the harness proves each one imports.
    enum Examples {
        /// A type's badge, the words a Type cell may hold, and a sample row (Name, Host / IP).
        static let types: [(type: HostType, words: String, name: String, host: String)] = [
            (.ssh, "ssh", "Core-SW1", "admin@10.0.0.1"),
            (.server, "server, srv", "Web-01", "root@192.0.2.10:2222"),
            (.docker, "docker, container", "App-Container", "deploy@192.0.2.20"),
            (.cloud, "cloud", "AWS-Bastion", "ec2-user@203.0.113.5"),
            (.jump, "jump, bastion", "Bastion-01", "ops@192.0.2.1"),
            (.telnet, "telnet", "Old-Switch", "10.0.0.50:23"),
            (.web, "web, https", "FortiGate GUI", "https://192.168.1.99"),
            (.rdp, "rdp", "Win-Server", "admin@192.0.2.30"),
            (.vnc, "vnc", "Office-Mac", "192.0.2.40"),
        ]

        static let csv = """
        Name,Host / IP,Type,Group
        Core-SW1,admin@10.0.0.1,ssh,Head Office
        Old-Switch,10.0.0.50:23,telnet,Lab
        FortiGate GUI,https://192.168.1.99,web,
        """

        static let json = """
        [
          {"name": "Core-SW1", "host": "10.0.0.1", "user": "admin",
           "type": "ssh", "group": "Head Office/Building A"},
          {"name": "Bastion-01", "host": "192.0.2.1", "port": 22, "type": "jump"}
        ]
        """

        static let sshConfig = """
        Host core-sw1
            HostName 10.0.0.1
            User admin
        Host web-01
            HostName 192.0.2.10
            Port 2222
            ProxyJump bastion-01
        """

    }
}
