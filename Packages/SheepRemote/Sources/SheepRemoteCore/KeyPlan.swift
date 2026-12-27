import Foundation

/// A PC key: the XT scan code (0xE0-prefixed codes have bit 7 set, as RFB and RDP both want) + X11 keysym.
public struct RemoteKey: Equatable, Sendable {
    public let scancode: UInt32, keysym: UInt32
    public init(_ s: UInt32, _ k: UInt32) { scancode = s; keysym = k }
    public static let control = RemoteKey(0x1D, 0xFFE3), shift = RemoteKey(0x2A, 0xFFE1), alt = RemoteKey(0x38, 0xFFE9)
    public static let windows = RemoteKey(0xDB, 0xFFEB)
}
public struct Mods: OptionSet, Sendable { public let rawValue: Int; public init(rawValue: Int) { self.rawValue = rawValue }
    public static let command = Mods(rawValue: 1), shift = Mods(rawValue: 2), option = Mods(rawValue: 4), control = Mods(rawValue: 8) }

/// Who gets a key while a remote desktop has the focus. Pure, by key CODE, so it is the same on a Thai layout.
public enum KeyPlan {
    public enum Target: Sendable { case pc, mac }
    public enum Verdict: Equatable, Sendable { case app, send(mods: [RemoteKey], key: RemoteKey), ignore }

    /// ⌘ chords the app keeps: T W K Q N , ` H M D Y 0-9 (⌘⇧/ = the Guide goes by the ⇧ rule).
    static let appCommand: Set<UInt16> = [17, 13, 40, 12, 45, 43, 50, 4, 46, 2, 16, 29, 18, 19, 20, 21, 23, 22, 26, 28, 25]

    public static func verdict(keyCode: UInt16, mods: Mods, target: Target) -> Verdict {
        guard let key = keys[keyCode] else { return .ignore }
        var send: [RemoteKey] = []
        if mods.contains(.command) {
            // ⌘⇧ / ⌘⌥ / ⌘⌃ chords are the app's (split, panes, tabs), except ⌘⇧Z / S / V / C (⌘⇧C = Ctrl+Shift+C, copy in a Linux terminal).
            if !mods.isDisjoint(with: [.option, .control]) || appCommand.contains(keyCode) { return .app }
            if mods.contains(.shift), ![6, 1, 9, 8].contains(keyCode) { return .app }
            if target == .pc {
                // Mac text movement: ⌘← → = Home End, ⌘↑ ↓ = Ctrl+Home End.
                switch keyCode {
                case 123: return .send(mods: [], key: keys[115]!)
                case 124: return .send(mods: [], key: keys[119]!)
                case 126: return .send(mods: [.control], key: keys[115]!)
                case 125: return .send(mods: [.control], key: keys[119]!)
                case 6 where mods.contains(.shift): return .send(mods: [.control], key: keys[16]!)   // ⌘⇧Z = Ctrl+Y
                default: send.append(.control)
                }
            } else { send.append(.windows) }                  // a Mac: ⌘ stays ⌘ (Super)
        }
        if mods.contains(.control) { send.append(.control) }
        if mods.contains(.option) {
            // ⌥← → on a PC = by word.
            if target == .pc, keyCode == 123 || keyCode == 124 { send.append(.control) } else { send.append(.alt) }
        }
        if mods.contains(.shift) { send.append(.shift) }
        return .send(mods: send, key: key)
    }

    /// The key a chord means: by the letter the layout has there, so ⌘Z is undo on a German keyboard and ⌘Q quits on a
    /// French one; by its place when the layout has no Latin letter there (Thai).
    public static func chordKey(keyCode: UInt16, letter: String?) -> UInt16 {
        guard let c = letter?.lowercased().unicodeScalars.first, letter?.unicodeScalars.count == 1, ("a"..."z").contains(c) else { return keyCode }
        return letterKeys[c] ?? keyCode
    }
    private static let letterKeys: [Unicode.Scalar: UInt16] = Dictionary(uniqueKeysWithValues: keys.compactMap { code, k in Unicode.Scalar(k.keysym).flatMap { ("a"..."z").contains($0) ? ($0, code) : nil } })
    /// The letter a ⌘ or ⌃ chord means on this layout. With ⌘ what the layout types under ⌘ comes first ("Dvorak – QWERTY ⌘").
    public static func chordLetter(characters: String?, plain: String?, command: Bool) -> String? {
        if command, let c = characters?.lowercased().unicodeScalars, c.count == 1, ("a"..."z").contains(c.first!) { return characters }
        return plain?.allSatisfy(\.isASCII) == true ? plain : characters
    }
    /// What ⌥ composes where a layout keeps its @ { } [ ] | \ there. Nil = ⌥ is Alt (a US layout's ⌥ gives no ASCII).
    public static func optionText(_ characters: String) -> String? {
        guard characters.unicodeScalars.count == 1, let c = characters.unicodeScalars.first, (0x21...0x7E).contains(c.value) else { return nil }; return characters
    }
    /// The keysym with Shift down: in RFB the keysym says what is typed, Shift is only a hint.
    static func shiftedSym(_ k: UInt32) -> UInt32 {
        guard k < 0x100, let u = Unicode.Scalar(k) else { return k }
        return (shifted[u] ?? (("a"..."z").contains(u) ? Unicode.Scalar(k - 32)! : u)).value
    }

    /// What to send for a key without ⌘ ⌃ ⌥: the text itself when it is not what a US keyboard types there (Thai, é, a
    /// Caps Lock capital), nil when the key does it.
    public static func text(keyCode: UInt16, shift: Bool, characters: String) -> String? {
        guard let first = characters.unicodeScalars.first, first.value >= 0x20, first.value != 0x7F, !(0xF700...0xF8FF).contains(first.value) else { return nil }
        // The number pad's signs are text too, and keys only in a chord (⌃+).
        guard let k = keys[keyCode], !(0xFFAA...0xFFAF).contains(k.keysym) else { return characters }
        guard k.keysym < 0x100, let u = Unicode.Scalar(k.keysym) else { return nil }
        let plain = String(u), upper = shifted[u].map(String.init) ?? plain.uppercased()
        return characters == (shift ? upper : plain) ? nil : characters
    }
    private static let shifted: [Unicode.Scalar: Unicode.Scalar] = Dictionary(uniqueKeysWithValues: zip("1234567890-=[];'`\\,./".unicodeScalars, "!@#$%^&*()_+{}:\"~|<>?".unicodeScalars))

    static let keys: [UInt16: RemoteKey] = {
        var m: [UInt16: RemoteKey] = [:]
        func row(_ codes: [UInt16], _ chars: String, _ first: UInt32) {
            for (i, c) in chars.unicodeScalars.enumerated() { m[codes[i]] = RemoteKey(first + UInt32(i), c.value) }
        }
        row([18, 19, 20, 21, 23, 22, 26, 28, 25, 29, 27, 24], "1234567890-=", 0x02)
        row([12, 13, 14, 15, 17, 16, 32, 34, 31, 35, 33, 30], "qwertyuiop[]", 0x10)
        row([0, 1, 2, 3, 5, 4, 38, 40, 37, 41, 39, 50], "asdfghjkl;'`", 0x1E)
        row([42, 6, 7, 8, 9, 11, 45, 46, 43, 47, 44], "\\zxcvbnm,./", 0x2B)
        for (c, s, k) in [(53, 0x01, 0xFF1B), (51, 0x0E, 0xFF08), (48, 0x0F, 0xFF09), (36, 0x1C, 0xFF0D), (49, 0x39, 0x20),
                          (76, 0x9C, 0xFF8D), (123, 0xCB, 0xFF51), (126, 0xC8, 0xFF52), (124, 0xCD, 0xFF53), (125, 0xD0, 0xFF54),
                          (115, 0xC7, 0xFF50), (119, 0xCF, 0xFF57), (116, 0xC9, 0xFF55), (121, 0xD1, 0xFF56), (117, 0xD3, 0xFFFF),
                          (122, 0x3B, 0xFFBE), (120, 0x3C, 0xFFBF), (99, 0x3D, 0xFFC0), (118, 0x3E, 0xFFC1), (96, 0x3F, 0xFFC2),
                          (97, 0x40, 0xFFC3), (98, 0x41, 0xFFC4), (100, 0x42, 0xFFC5), (101, 0x43, 0xFFC6), (109, 0x44, 0xFFC7),
                          (103, 0x57, 0xFFC8), (111, 0x58, 0xFFC9),
                          // A PC keyboard on this Mac: Insert (Help), Print Screen (F13), Scroll Lock (F14), Menu; then the pad's * + / -.
                          (114, 0xD2, 0xFF63), (105, 0xB7, 0xFF61), (107, 0x46, 0xFF14), (110, 0xDD, 0xFF67),
                          (67, 0x37, 0xFFAA), (69, 0x4E, 0xFFAB), (75, 0xB5, 0xFFAF), (78, 0x4A, 0xFFAD)] as [(UInt16, UInt32, UInt32)] { m[c] = RemoteKey(s, k) }
        return m
    }()
}
