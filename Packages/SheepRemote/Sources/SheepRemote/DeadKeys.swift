import Carbon
import Foundation

/// ⌥N is a dead "~" on a German or French layout, and there no other key makes one: the input method must have it, or "~"
/// cannot be typed at all. Where a key without ⌥ makes the character (US), ⌥N stays Alt+N.
enum DeadKeys {
    static func onlyWithOption(_ code: UInt16, shift: Bool, layout: Data? = current) -> Bool {
        guard let layout else { return false }
        let option = UInt32(optionKey >> 8), up = UInt32(shiftKey >> 8), press = option | (shift ? up : 0)
        guard typed(layout, code, press, dead: true).isEmpty else { return false }
        let made = typed(layout, code, press, dead: false)
        guard ["~", "^", "`"].contains(made) else { return false }
        return !(0..<51).contains { c in [0, up].contains { typed(layout, c, $0, dead: false) == made } }
    }
    static var current: Data? { TISCopyCurrentKeyboardLayoutInputSource().flatMap { data($0.takeRetainedValue()) } }
    static func data(_ source: TISInputSource) -> Data? {
        TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData).map { Unmanaged<CFData>.fromOpaque($0).takeUnretainedValue() as Data }
    }
    /// `dead: false` = the character a dead key shows by itself.
    private static func typed(_ layout: Data, _ code: UInt16, _ mods: UInt32, dead: Bool) -> String {
        layout.withUnsafeBytes { p in
            guard let l = p.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return "" }
            var state: UInt32 = 0, n = 0, out = [UniChar](repeating: 0, count: 4)
            let r = UCKeyTranslate(l, code, UInt16(kUCKeyActionDown), mods, UInt32(LMGetKbdType()), dead ? 0 : OptionBits(kUCKeyTranslateNoDeadKeysMask), &state, out.count, &n, &out)
            return r == noErr ? String(decoding: out[..<n], as: UTF16.self) : ""
        }
    }
}
