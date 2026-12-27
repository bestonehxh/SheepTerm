import Foundation

// Danger Command Guard (5.0 (22)): a command that restarts, erases or
// factory-resets the device is held until the user says Send. Foundation
// only and in `sharedSources` (root Package.swift), like SafePastePlan: the
// rules are the same on Windows. The hook (holding the Return, the card) is
// `SessionTerminalHost`; ARCHITECTURE.md §25.
//
// The list is FIXED, like the highlight packs — no user editing. It is
// deliberately short: everything on it ends the session or the device's
// configuration in one line. Interface `shutdown` and `clear …` are NOT on
// it (the user's call, 2026-10-16): a pasted config is full of them, and a
// question on every one would teach the user to click Send without reading.

public nonisolated enum CommandGuard {
    /// One dangerous command: its words, each with the shortest abbreviation
    /// the device accepts (`wr er` is `write erase` on IOS), and a test for
    /// the words after them.
    struct Rule: Sendable {
        /// Display form ("write erase"), also what a test names.
        let name: String
        let words: [(full: String, minimum: Int)]
        let arguments: Arguments
        /// Only outside configuration mode: Aruba CX's `boot system`
        /// reboots from the exec prompt, IOS's is a harmless config line.
        let execOnly: Bool
        /// nil = every family. Linux's `shutdown` is the machine; on a
        /// switch the same word shuts one interface — so it belongs to the
        /// families where it means the first.
        let vendors: Set<Vendor>?

        enum Arguments: Sendable {
            case any
            /// Nothing after the words (`boot` alone, not `boot system …`)
            case none
            /// `reload cancel` undoes a scheduled reload.
            case notFirst(String, minimum: Int)
            /// `delete flash:…` — a file on the box. Junos/FortiOS `delete`
            /// edits config (and an IPv6 address has colons too), so only a
            /// file-system prefix counts.
            case fileSystem
            /// `init 0` / `init 6`, not `init` alone.
            case exactly(Set<String>)
        }

        /// `"wr:ite e:rase"` — the part before `:` is the shortest
        /// abbreviation; no `:` means the whole word.
        init(_ spec: String, _ arguments: Arguments = .any, execOnly: Bool = false, vendors: Set<Vendor>? = nil) {
            var words: [(String, Int)] = []
            var display: [String] = []
            for part in spec.split(separator: " ") {
                let pieces = part.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                let full = pieces.joined()
                words.append((full, pieces.count == 2 ? pieces[0].count : full.count))
                display.append(full)
            }
            self.name = display.joined(separator: " ")
            self.words = words
            self.arguments = arguments
            self.execOnly = execOnly
            self.vendors = vendors
        }
    }

    static let rules: [Rule] = [
        // Cisco IOS / IOS-XE / NX-OS, ArubaOS, Comware, Aruba CX
        Rule("rel:oad", .notFirst("cancel", minimum: 2)),
        Rule("wr:ite e:rase"),
        Rule("er:ase"),
        Rule("form:at"),
        Rule("del:ete", .fileSystem),
        Rule("factory:-reset"),
        Rule("cry:pto k:ey z:eroize"),
        Rule("boot sys:tem", execOnly: true),
        // ArubaOS-Switch / ProCurve: `boot` alone reboots (exec prompt only).
        Rule("boot", .none, execOnly: true),
        // NX-OS image install (reloads the switch)
        Rule("ins:tall all"),
        // MikroTik RouterOS — absolute (`/system reboot`) or from the root
        // prompt (`system reboot`); one leading `/` is dropped in `match`.
        Rule("sys:tem reb:oot"),
        Rule("sys:tem res:et-configuration"),
        Rule("reset-c:onfiguration"),          // inside RouterOS's /system menu
        // Huawei VRP, Comware, Linux, Gaia
        Rule("reb:oot"),
        Rule("res:et sa:ved-configuration"),
        Rule("res:et fa:ctory-configuration"),
        // FortiOS
        Rule("exe:cute reb:oot"),
        Rule("exe:cute shu:tdown"),
        Rule("exe:cute fac:toryreset"),
        Rule("exe:cute factoryreset2"),
        Rule("exe:cute formatl:ogdisk"),
        Rule("exe:cute erase-d:isk"),
        Rule("exe:cute disk f:ormat"),
        Rule("exe:cute res:tore"),
        // Junos
        Rule("req:uest sys:tem reb:oot"),
        Rule("req:uest sys:tem h:alt"),
        Rule("req:uest sys:tem power-o:ff"),
        Rule("req:uest sys:tem z:eroize"),
        Rule("req:uest vmh:ost reb:oot"),
        // PAN-OS
        Rule("req:uest res:tart sys:tem"),
        Rule("req:uest shu:tdown sys:tem"),
        Rule("req:uest sys:tem private-data-reset"),
        // systemd: unambiguous on any host
        Rule("systemctl reboot"),
        Rule("systemctl poweroff"),
        Rule("systemctl halt"),
        // Linux / Check Point Gaia only (see `vendors`)
        Rule("shutdown", .notFirst("-c", minimum: 2), vendors: [.linux, .containers, .gaia]),   // -c cancels one
        Rule("halt", vendors: [.linux, .containers, .gaia]),
        Rule("poweroff", vendors: [.linux, .containers, .gaia]),
        Rule("init", .exactly(["0", "6"]), vendors: [.linux, .containers, .gaia]),
    ]

    /// Words in front of a command that run it from somewhere else: IOS
    /// `do` in config mode, Junos `run`, a server's `sudo`.
    static let passThrough: Set<String> = ["do", "run", "sudo"]

    /// The same on a server (6.2 (15)): programs and shell words that run the
    /// command after them. Not for a switch, where they mean nothing.
    static let shellWrappers: Set<String> = ["nohup", "env", "time", "exec", "nice", "command", "builtin", "setsid", "doas", "ionice", "stdbuf", "timeout", "eval",
                                             // … and the shell's own words a command stands behind.
                                             "if", "then", "elif", "else", "while", "until", "{"]
    /// First words whose rest is free text on a switch, and the marks that
    /// start a comment: with the family unknown such a line is not read as a
    /// shell's (`description Power & Reboot schedule`).
    static let freeText: Set<String> = ["description", "desc", "name", "banner", "remark", "comment", "location", "contact", "snmp-server"]
    /// sudo's and systemctl's long flags whose value may be the next word.
    static let longFlagsWithValue: Set<String> = ["--user", "--group", "--host", "--prompt", "--chdir", "--chroot", "--role", "--type", "--close-from",
                                                  "--command-timeout", "--other-user", "--machine", "--message", "--when"]
    /// `sh -c 'reboot'`: shells that run what follows their `-c`.
    static let shells: Set<String> = ["sh", "bash", "zsh", "dash", "ksh", "ash", "su"]
    /// Families whose prompt may be a shell's (`.auto`: not known yet).
    static let shellVendors: Set<Vendor> = [.auto, .linux, .containers, .gaia]

    /// `/sbin/reboot`, `/usr/sbin/halt`: the program is what counts.
    static let binDirectories: Set<String> = ["bin", "sbin", "usr"]

    static let fileSystems = ["flash", "bootflash", "nvram", "disk", "slot", "usb", "usbflash",
                              "sdflash", "sd", "harddisk", "cfcard", "bootdisk"]

    /// The rule `command` hits, or nil. `prompt` is the device's prompt in
    /// front of it on screen (nil for a pasted line): `(config` in it means
    /// configuration mode. `vendor` = the session's family (`.auto` when
    /// unknown — the family-only rules then stay quiet).
    static func match(_ command: String, prompt: String? = nil, vendor: Vendor = .auto) -> Rule? {
        let inConfig = prompt?.lowercased().contains("(config") ?? false
        let shell = shellVendors.contains(vendor)
        // While the family is not known the line is read both ways: as a
        // switch does (abbreviations, no shell syntax) and as a shell does —
        // where a program has no abbreviation, so `description core (rel 2)`
        // is not a `reload`.
        let exact = vendor == .auto
        if exact {
            for segment in segments(of: command) {
                if let rule = match(words: segment, shell: false, exact: false, prompt: prompt, inConfig: inConfig, vendor: vendor) { return rule }
            }
        }
        if exact, let first = command.lowercased().split(whereSeparator: \.isWhitespace).first,
           freeText.contains(String(first)) || first.hasPrefix("!") || first.hasPrefix("#") { return nil }
        // `show run | i x; reload` — a server shell runs every part.
        for segment in segments(of: command, shell: shell) {
            // The words as typed first: `exec shutdown` is FortiOS's own
            // command as well as a shell running `shutdown`.
            if let rule = match(words: segment, shell: shell, exact: exact, prompt: prompt, inConfig: inConfig, vendor: vendor) { return rule }
            guard shell else { continue }
            let inner = unwrapped(segment)
            if inner != segment, let rule = match(words: inner, shell: shell, exact: exact, prompt: prompt, inConfig: inConfig, vendor: vendor) { return rule }
        }
        return nil
    }

    /// One command's words against the rules.
    private static func match(words typed: [String], shell: Bool, exact: Bool, prompt: String?, inConfig: Bool, vendor: Vendor) -> Rule? {
        var words = typed
        while let first = words.first, passThrough.contains(shell ? program(first) : first) {
            words.removeFirst()
            // `sudo -n reboot`: the wrapper's own flags go with it —
            // and the value of the ones that take one (`-u root`).
            while let flag = words.first, flag.hasPrefix("-") {
                words.removeFirst()
                if longFlagsWithValue.contains(flag), !words.isEmpty { words.removeFirst(); continue }
                guard !flag.hasPrefix("--"), !words.isEmpty else { continue }
                // `-iu root` too: the first letter that takes a value takes
                // the rest of its cluster (`-uroot`), or the next word when
                // nothing follows it.
                let letters = flag.dropFirst()
                // Case matters: `-h host` and `-p prompt`, but `-H` and `-P`
                // alone (`segments` keeps a flag's case for this).
                guard let value = letters.firstIndex(where: { "ughprtCDRTU".contains($0) }),
                      letters.index(after: value) == letters.endIndex else { continue }
                words.removeFirst()
            }
            if shell { words = unwrapped(words) }
        }
        guard !words.isEmpty else { return nil }
        // RouterOS: `/system reboot` is `system reboot` from the root,
        // and v7's `/sys/reb` the same words joined by slashes. A
        // server's `/sbin/reboot` is the program at the end of the path.
        if words[0].hasPrefix("/") { words[0].removeFirst() }
        if words[0].contains("/") {
            let parts = words[0].split(separator: "/").map(String.init)
            if let first = parts.first, binDirectories.contains(first), let program = parts.last {
                words[0] = program
            } else {
                words.replaceSubrange(0...0, with: parts)
            }
            guard !words.isEmpty else { return nil }
        }
        // `systemctl --force reboot`: its flags stand before the verb.
        if words[0] == "systemctl" {
            while words.count > 1, words[1].hasPrefix("-") {
                // `-H host`, `--machine web1`; `--host=…` holds its own.
                let takesValue = (["-H", "-M"].contains(words[1]) || longFlagsWithValue.contains(words[1])) && words.count > 3
                words.removeSubrange(1...(takesValue ? 2 : 1))
            }
        }
        words = words.map { $0.lowercased() }
        for rule in rules {
            if let vendors = rule.vendors, !vendors.contains(vendor) { continue }
            // Exec-only needs a prompt that says exec: a pasted IOS
            // `show run` holds `boot system flash:…` config lines.
            if rule.execOnly, prompt == nil || inConfig { continue }
            if matches(rule, words, exact: exact) { return rule }
        }
        return nil
    }

    static func isDangerous(_ command: String, prompt: String? = nil, vendor: Vendor = .auto) -> Bool {
        match(command, prompt: prompt, vendor: vendor) != nil
    }

    /// Dangerous for at least one of `vendors` (Broadcast: one question for
    /// tabs of several families).
    static func isDangerous(_ command: String, anyOf vendors: Set<Vendor>) -> Bool {
        vendors.contains { isDangerous(command, vendor: $0) }
    }

    /// What to do with a Return the user just typed.
    public enum ReturnDecision: Equatable, Sendable {
        case send
        /// Hold it and ask; the text is what the card shows.
        case ask(String)
        /// The screen is behind the keys and the keys alone do not tell:
        /// hold it until the echo arrives (`afterEcho`), at most a moment.
        case waitForEcho
    }

    /// `typed` = `TypedLine.text`; `screen` = the cursor's line cut into
    /// prompt and command (nil when it is not one); `screenIsCurrent` =
    /// the echo of the last key has arrived (`HistoryEchoGate`).
    static func onReturn(typed: String?, screen: (prompt: String, command: String)?,
                                screenIsCurrent: Bool, vendor: Vendor) -> ReturnDecision {
        // The keys spell it: no need to wait for anything. The screen's
        // prompt (even a stale one) still says whether this is config mode.
        if let typed {
            let command = typed.trimmingCharacters(in: .whitespaces)
            if isDangerous(command, prompt: screen?.prompt, vendor: vendor) { return .ask(command) }
        }
        if screenIsCurrent {
            guard let screen, isDangerous(screen.command, prompt: screen.prompt, vendor: vendor) else { return .send }
            return .ask(screen.command)
        }
        // Behind, but every key since the last Return was a plain one and
        // they spell nothing on the list: the line IS those keys.
        return typed != nil ? .send : .waitForEcho
    }

    /// After the wait: whatever the screen shows now decides. A line still
    /// half-echoed is checked as it stands — the rules accept abbreviations,
    /// so `rel` already counts.
    static func afterEcho(screen: (prompt: String, command: String)?, vendor: Vendor) -> ReturnDecision {
        guard let screen, isDangerous(screen.command, prompt: screen.prompt, vendor: vendor) else { return .send }
        return .ask(screen.command)
    }

    /// The Return answers a login / password QUESTION, so what was typed is
    /// not a command and the guard lets it go (`SessionTerminalHost.admitOutgoing`).
    ///
    /// Anchored to the END of the cursor's line (6.2 (7)): a password is not
    /// echoed, so its row is the question alone (`Password:`, `Enter
    /// passphrase for key '…':`); a username is, so the typed keys are taken
    /// off the end first (`Username: admin`). The old test found the words
    /// ANYWHERE in the row — prompt and command included — and let
    /// `PIN-core-sw1#reload`, `user@login:~$ sudo reboot` and
    /// `reload in 5 reason password-recovery` out unchecked. It is never an
    /// answer when the keys or the screen's command spell a dangerous one.
    /// (`CommandHistoryFilter.looksLikeCredentialPrompt` keeps the broad
    /// test: there, keeping a line OUT of history is the safe side.)
    static func answersCredentialPrompt(row: String, typed: String?, screen: (prompt: String, command: String)?,
                                        vendor: Vendor) -> Bool {
        let keys = typed?.trimmingCharacters(in: .whitespaces)
        if let keys, isDangerous(keys, prompt: screen?.prompt, vendor: vendor) { return false }
        if let screen, isDangerous(screen.command, prompt: screen.prompt, vendor: vendor) { return false }
        var line = row
        while let last = line.last, last == " " || last == "\t" { line.removeLast() }
        if let keys, !keys.isEmpty, line.hasSuffix(keys) {
            line.removeLast(keys.count)
            while let last = line.last, last == " " || last == "\t" { line.removeLast() }
        }
        guard line.utf16.count <= 512 else { return false }
        return credentialQuestion.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)) != nil
    }

    /// A credential word, then at most a short tail (`for key '…'`, `for
    /// admin@10.0.0.1`), then the colon that ENDS the line.
    private static let credentialQuestion = try! NSRegularExpression(
        pattern: #"(password|passphrase|passcode|secret|\bpin\b|\benter\b.*\bkey\b|\b(user ?name|login))[^\n]{0,200}:$"#,
        options: [.caseInsensitive])

    /// Indices of the lines of a paste/snippet that hit a rule.
    static func dangerousLines(_ lines: [String], vendor: Vendor = .auto) -> [Int] {
        lines.indices.filter { isDangerous(lines[$0], vendor: vendor) }
    }

    /// Safe Paste's review: " 2 of them can restart or erase the device."
    /// after its own sentence — nothing when none.
    public static func reviewNote(_ count: Int) -> String {
        switch count {
        case 0: return ""
        case 1: return " One of them can restart or erase the device."
        default: return " \(count) of them can restart or erase the device."
        }
    }

    /// Each line's UTF-16 range in `lines.joined(separator: "\n")` (the
    /// review's text view, to colour the dangerous ones).
    public static func lineRanges(_ lines: [String]) -> [NSRange] {
        var location = 0
        return lines.map { line in
            let length = (line as NSString).length
            defer { location += length + 1 }
            return NSRange(location: location, length: length)
        }
    }

    /// `nohup reboot`, `FOO=1 env -i nice -n 5 reboot`, `su -c reboot`: the
    /// command those run (a server's shell).
    private static func unwrapped(_ segment: [String]) -> [String] {
        var words = segment
        while let typed = words.first {
            if typed.contains("="), !typed.hasPrefix("=") { words.removeFirst(); continue }
            let first = program(typed)
            // `su -c reboot`, `su -lc …`, `bash -c 'reboot'`; a shell with a
            // file to run is that file's business.
            if shells.contains(first) {
                guard let flag = words.firstIndex(where: { $0 == "--command" || ($0.hasPrefix("-") && !$0.hasPrefix("--") && $0.hasSuffix("c")) }),
                      // (`-o pipefail` has a value; su also takes a user name.)
                      first == "su" || (1..<flag).allSatisfy({ words[$0].hasPrefix("-") || words[$0 - 1].hasSuffix("o") }) else { break }
                words.removeFirst(flag + 1)
                continue
            }
            guard shellWrappers.contains(first) else { break }
            // `command -v reboot` only looks the program up.
            if first == "command", words.count > 1, words[1].hasPrefix("-"), words[1].lowercased().contains("v") { return [] }
            words.removeFirst()
            while let flag = words.first, flag.hasPrefix("-") {
                words.removeFirst()
                // The flags that take a value of their own.
                let takesValue = (first == "env" && ["-u", "-C"].contains(flag)) || (first == "doas" && ["-u", "-C"].contains(flag))
                    || (first == "nice" && flag == "-n") || (first == "ionice" && ["-c", "-n"].contains(flag))
                    || (first == "stdbuf" && ["-i", "-o", "-e"].contains(flag)) || (first == "timeout" && ["-k", "-s"].contains(flag))
                    || (first == "exec" && flag == "-a")
                if takesValue, !words.isEmpty { words.removeFirst() }
            }
            if first == "timeout", !words.isEmpty { words.removeFirst() }      // its duration
        }
        return words
    }

    /// `/usr/bin/env` → `env`; any other word is itself.
    private static func program(_ word: String) -> String {
        guard word.hasPrefix("/") else { return word }
        let parts = word.split(separator: "/")
        guard let first = parts.first, parts.count > 1, binDirectories.contains(String(first)) else { return word }
        return String(parts.last!)
    }

    /// Lowercased words (a flag keeps its case), split at `;`, `&&`, `||` and cut at a pipe.
    /// `shell`: also cut at a lone `&` and a pipe (the next program runs), a
    /// `( )` where a command may stand, and drop the quotes around a word.
    /// `$( )` and backquotes — inside double quotes too — are a line of their
    /// own; the words around them stay one command.
    static func segments(of command: String, shell: Bool = false) -> [[String]] {
        guard command.utf8.count <= 4096 else { return [] }
        var out: [[String]] = []
        var current: [String] = []
        var word = ""
        var skipping = false
        var quote: Character?
        /// The word had quotes: `""` is a word too (`sudo -p "" reboot`).
        var quoted = false
        /// Open brackets, innermost last: what the command around a `$( )` or
        /// backquotes had so far; `.text` = a bracket that is only a letter.
        enum Open { case text, group, substitution(close: Character, words: [String], word: String, skipping: Bool, quote: Character?) }
        var open: [Open] = []
        func endWord() {
            if !word.isEmpty || quoted, !skipping { current.append(word) }
            word = ""
            quoted = false
        }
        func endSegment() {
            endWord()
            if !current.isEmpty { out.append(current) }
            current = []
            skipping = false
        }
        var chars = Array(command)
        chars.append(" ")
        var i = 0
        while i < chars.count {
            let c = chars[i]
            let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
            if shell {
                // `grep error\|reboot log`: the letter after a backslash is only a letter.
                if c == "\\", quote != "'" {
                    if i + 2 < chars.count, let next { word += next.lowercased() }
                    i += 2
                    continue
                }
                if let mark = quote, c == mark { quote = nil; i += 1; continue }
                if quote != "'" {
                    if case .substitution(let close, let words, let part, let skip, let outer)? = open.last, c == close, quote == nil {
                        endSegment()
                        open.removeLast()
                        (current, word, skipping, quote) = (words, part, skip, outer)
                        i += 1
                        continue
                    }
                    if c == "`" || (c == "$" && next == "(") {
                        open.append(.substitution(close: c == "`" ? "`" : ")", words: current, word: word, skipping: skipping, quote: quote))
                        (current, word, skipping, quote, quoted) = ([], "", false, nil, false)
                        i += c == "`" ? 1 : 2
                        continue
                    }
                }
                if quote == nil {
                    if c == "\"" || c == "'" { quote = c; quoted = true; i += 1; continue }
                    if c == "(" {
                        // A subshell only where a command may start; after a
                        // command's words it is text (`description HQ (er)`).
                        if word.isEmpty, unwrapped(current).isEmpty {
                            endSegment()
                            open.append(.group)
                            i += 1
                            continue
                        }
                        open.append(.text)
                    } else if c == ")" {
                        // One that nothing opened is text (`1) reload`).
                        if case .text? = open.last {
                            open.removeLast()
                        } else if case .group? = open.last {
                            open.removeLast()
                            endSegment()
                            i += 1
                            continue
                        }
                    }
                    // `2>&1`, `&>` redirect: no command starts there.
                    let redirect = c == "&" && (next == ">" || (i > 0 && chars[i - 1] == ">"))
                    if (c == "&" && next != "&" && !redirect) || (c == "|" && next != "|") {
                        endSegment()
                        i += 1
                        continue
                    }
                }
            }
            if c == ";" || (c == "&" && next == "&") || (c == "|" && next == "|") {
                endSegment()
                if c != ";" { i += 1 }
            } else if c == "|" {
                // `cmd | include x`: the rest is a filter, not a command —
                // until the next `;`.
                endWord()
                skipping = true
            } else if c == " " || c == "\t" {
                endWord()
            } else {
                word += word.hasPrefix("-") ? String(c) : c.lowercased()
            }
            i += 1
        }
        endSegment()
        // Never closed: what stood before it still counts.
        for case .substitution(_, let words, let part, _, _) in open {
            (current, word) = (words, part)
            endSegment()
        }
        return out
    }

    static func matches(_ rule: Rule, _ words: [String], exact: Bool = false) -> Bool {
        guard words.count >= rule.words.count else { return false }
        for (index, spec) in rule.words.enumerated() {
            let typed = words[index]
            guard exact ? typed == spec.full : typed.count >= spec.minimum && spec.full.hasPrefix(typed) else { return false }
        }
        let rest = words.dropFirst(rule.words.count)
        switch rule.arguments {
        case .any:
            return true
        case .none:
            return rest.isEmpty
        case .notFirst(let word, let minimum):
            guard let first = rest.first else { return true }
            return !(first.count >= minimum && word.hasPrefix(first))
        case .fileSystem:
            return rest.contains(where: isFileSystemPath)
        case .exactly(let allowed):
            return rest.count == 1 && allowed.contains(rest[rest.startIndex])
        }
    }

    /// `flash:x.bin`, `bootflash:/x`, `disk0:`, `usb1:` — a name from the
    /// list, optional digits, a colon.
    static func isFileSystemPath(_ word: String) -> Bool {
        guard let colon = word.firstIndex(of: ":") else { return false }
        var name = word[..<colon]
        while let last = name.last, last.isNumber { name.removeLast() }
        return fileSystems.contains(String(name))
    }
}

/// The same rules for a caller that holds the family as its raw name
/// (`Vendor.rawValue`; Windows keeps no `Vendor`), as `CoreHighlight` does
/// for the highlight packs. An unknown name reads as `.auto`.
extension CommandGuard {
    public static func isDangerous(_ command: String, prompt: String? = nil, vendor name: String) -> Bool {
        isDangerous(command, prompt: prompt, vendor: Vendor(rawValue: name) ?? .auto)
    }

    /// Broadcast: dangerous for any of the ticked tabs' families.
    public static func isDangerous(_ command: String, anyOf names: [String]) -> Bool {
        isDangerous(command, anyOf: Set(names.map { Vendor(rawValue: $0) ?? .auto }))
    }

    public static func onReturn(typed: String?, screen: (prompt: String, command: String)?,
                                screenIsCurrent: Bool, vendor name: String) -> ReturnDecision {
        onReturn(typed: typed, screen: screen, screenIsCurrent: screenIsCurrent, vendor: Vendor(rawValue: name) ?? .auto)
    }

    public static func afterEcho(screen: (prompt: String, command: String)?, vendor name: String) -> ReturnDecision {
        afterEcho(screen: screen, vendor: Vendor(rawValue: name) ?? .auto)
    }

    public static func answersCredentialPrompt(row: String, typed: String?, screen: (prompt: String, command: String)?,
                                               vendor name: String) -> Bool {
        answersCredentialPrompt(row: row, typed: typed, screen: screen, vendor: Vendor(rawValue: name) ?? .auto)
    }

    public static func dangerousLines(_ lines: [String], vendor name: String) -> [Int] {
        dangerousLines(lines, vendor: Vendor(rawValue: name) ?? .auto)
    }

    /// The command as the dangerous-command card shows it: one line of at
    /// most `maxChars` characters (a monospaced line) that always keeps the
    /// part that made it dangerous in view — `show int ; reload ; show …`
    /// must not read as a harmless `show int…` (review 6.0 (11)). A part
    /// longer than the line keeps its start and its end; context around it
    /// is added both ways while it fits, `…` marking what was cut. Any
    /// family's rule counts (the card does not know the session's).
    public static func shown(_ command: String, maxChars: Int) -> String {
        let chars = Array(command)
        guard chars.count > maxChars, maxChars >= 3 else { return command }
        // The raw parts, at `;`, `&&` and `||` as `segments(of:)` splits them.
        var parts: [Range<Int>] = []
        var start = 0, i = 0
        while i < chars.count {
            let c = chars[i], next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
            if c == ";" || (c == "&" && next == "&") || (c == "|" && next == "|") {
                parts.append(start..<i)
                i += c == ";" ? 1 : 2
                start = i
            } else { i += 1 }
        }
        parts.append(start..<chars.count)
        let every = Set(Vendor.allCases)
        var hit = parts.first { isDangerous(String(chars[$0]), anyOf: every) } ?? 0..<chars.count
        // A server shell runs more parts than those: `a & reboot & b`,
        // `yes | reboot`, `$(reboot)`.
        var from = hit.lowerBound
        for index in hit.lowerBound...hit.upperBound where index == hit.upperBound || "&|()`".contains(chars[index]) {
            if isDangerous(String(chars[from..<index]), anyOf: every) { hit = from..<index; break }
            from = index + 1
        }
        // Without the blanks around it.
        while hit.lowerBound < hit.upperBound, chars[hit.lowerBound] == " " { hit = (hit.lowerBound + 1)..<hit.upperBound }
        while hit.upperBound > hit.lowerBound, chars[hit.upperBound - 1] == " " { hit = hit.lowerBound..<(hit.upperBound - 1) }
        if hit.count + 2 >= maxChars {
            // The part alone is too long: its start and its end.
            let room = maxChars - 1, head = (room + 1) / 2, tail = room - head
            return String(chars[hit.lowerBound..<(hit.lowerBound + head)]) + "…" + String(chars[(hit.upperBound - tail)..<hit.upperBound])
        }
        var lo = hit.lowerBound, hi = hit.upperBound
        func width() -> Int { (hi - lo) + (lo > 0 ? 1 : 0) + (hi < chars.count ? 1 : 0) }
        var grew = true
        while grew {
            grew = false
            if lo > 0 { lo -= 1; if width() > maxChars { lo += 1 } else { grew = true } }
            if hi < chars.count { hi += 1; if width() > maxChars { hi -= 1 } else { grew = true } }
        }
        return (lo > 0 ? "…" : "") + String(chars[lo..<hi]) + (hi < chars.count ? "…" : "")
    }
}

/// What the user has typed on the current line, rebuilt from the keys —
/// valid only while every key since the last Return was a plain character,
/// Backspace or ⌃U. Anything the device could have expanded or replaced
/// (Tab, `?`, an arrow, a paste) makes it `nil`, and the screen decides.
///
/// It exists for speed: a fast typist's Return reaches the guard before the
/// device's echo of the last letters, so the screen still shows `relo`.
/// When the keys alone spell a dangerous command, the guard needs no echo.
public nonisolated struct TypedLine: Sendable, Equatable {
    public private(set) var text: String? = ""
    public static let maxLength = 300
    /// The last key was Backspace / Delete: its echo (`BS SP BS`, readline's
    /// `BS ESC [K`) is the device's answer to it, not a redraw.
    private var lastKeyErased = false

    public init() {}

    /// Bytes the user typed (one key's worth, as the view sends them).
    public mutating func typed(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        lastKeyErased = bytes == [0x7F] || bytes == [0x08]
        if bytes == [0x0D] || bytes == [0x0D, 0x0A] || bytes == [0x0A] || bytes == [0x03] || bytes == [0x15] {
            // Return (or ⌃J), ⌃C, ⌃U: a new, empty line.
            text = ""
            return
        }
        if bytes == [0x7F] || bytes == [0x08] {
            if text?.isEmpty == false { text?.removeLast() }
            return
        }
        // Printable text only (UTF-8 included). `?` is help on network CLIs
        // and the device redraws the line — not ours to predict.
        guard bytes.allSatisfy({ $0 >= 0x20 && $0 != 0x7F }),
              let string = String(bytes: bytes, encoding: .utf8), !string.contains("?") else {
            text = nil
            return
        }
        guard let current = text, current.count + string.count <= Self.maxLength else {
            text = nil
            return
        }
        text = current + string
    }

    /// Bytes the DEVICE sent (6.2 (7)). The echo of typed letters is those
    /// letters: printable bytes only. Anything else while keys are held here
    /// — a line break, a backspace that erases a `--More--`, a redraw — means
    /// the device did something with keys that had no Return of their own
    /// (Space / `q` at a pager, `y` at `[confirm]`, a log line reprinting the
    /// command), and the next command would be spelled after them
    /// (`  qreload` read as safe, sent with the echo behind). The line is
    /// then unknown, and the screen decides (`CommandGuard.onReturn`).
    public mutating func device(_ bytes: [UInt8]) {
        guard let current = text, !current.isEmpty, !bytes.isEmpty else { return }
        if bytes.allSatisfy({ $0 >= 0x20 && $0 != 0x7F }) { return }
        if lastKeyErased, bytes.allSatisfy({ ($0 >= 0x20 && $0 != 0x7F) || $0 == 0x08 || $0 == 0x1B }) { return }
        text = nil
    }

    /// Bytes that reached the line some other way (a paste, a snippet, a
    /// history pick): the line is no longer what the keys say.
    public mutating func other() {
        text = nil
    }

    /// Bytes the app sent that the user did not type: a paste, a snippet, a
    /// Safe Paste line, a terminal reply. Ending in Return leaves an empty
    /// line; printable text leaves a line we cannot spell; a reply (ESC …)
    /// changes nothing on it.
    public mutating func sent(_ bytes: [UInt8]) {
        if bytes.starts(with: [0x1B, 0x5B, 0x32, 0x30, 0x30, 0x7E]) {
            // A bracketed paste (ESC [200~ …): text on the line we cannot spell.
            text = nil
        } else if bytes.last == 0x0D || bytes.last == 0x0A {
            text = ""
        } else if bytes.first.map({ $0 >= 0x20 && $0 != 0x7F }) ?? false {
            text = nil
        }
    }
}

/// What a held Return lets go of when it is released (the echo came in
/// clean, or the user said Send): the Return itself and the keys typed
/// before it went out, but NOT what was typed behind a later Return — those
/// keys are a new line, and `show ver⏎reload⏎` typed fast used to send the
/// `reload⏎` with nobody asked. `again` goes back through the gate as if
/// just typed, so its first Return is checked (and held) like any other.
public nonisolated enum HeldKeys {
    /// Return, CR LF (LNM) or ⌃J — what the gate holds.
    public static func isReturn(_ key: [UInt8]) -> Bool {
        key == [0x0D] || key == [0x0D, 0x0A] || key == [0x0A]
    }

    /// Text that carries its own line break but arrived as a keystroke:
    /// Dictation's "reload new line", an input method or an accessibility
    /// typer committing several lines at once (6.2 (14)). It runs what it
    /// spells, so it is reviewed like a paste. An escape sequence (⌥Return,
    /// a kitty key) is a key, not text.
    public static func isTextWithReturn(_ key: [UInt8]) -> Bool {
        guard !isReturn(key), key.first != 0x1B else { return false }
        return key.contains { $0 == 0x0D || $0 == 0x0A }
    }

    public static func release(_ keys: [[UInt8]]) -> (now: [[UInt8]], again: [[UInt8]]) {
        guard let first = keys.firstIndex(where: isReturn) else { return (keys, []) }
        return (Array(keys[...first]), Array(keys[(first + 1)...]))
    }
}
