import Foundation

/// The terminal colour schemes, shared by SheepTerm for Mac (`Theme.terminalThemes`) and SheepTerm for Windows (through
/// SheepTermCore), so one theme means the same colours on both. Pure values.
///
/// 5.0 (17): every scheme is held to a readability floor on its own background (WCAG contrast): text ≥ 7, ANSI 1–15 ≥ 4.5,
/// "bright black" (8, dim text: comments, zsh autosuggestions) ≥ 3.5 — dim, but never gone. Colours below it were lifted in
/// lightness only (hue and saturation kept), so each theme still looks like itself. Solarized Dark had bright black EQUAL to
/// its background (contrast 1.0: autosuggestions were invisible). ANSI 0 is a background colour and is exempt.
/// `TerminalPalette.contrast` is the measure; the harness checks every scheme against the floor.
public nonisolated struct TerminalPalette: Equatable, Sendable {
    public let id: String
    public let name: String
    public let background: UInt32
    public let foreground: UInt32
    public let ansi: [UInt32]

    public static let foregroundFloor = 7.0
    public static let colorFloor = 4.5
    public static let dimFloor = 3.5

    public static let all: [TerminalPalette] = [
        // 5.0 (17) readability: was 8 565D6B
        TerminalPalette(
            id: "sheepterm", name: "SheepTerm",
            background: 0x1E2128, foreground: 0xEDEFF3,
            ansi: [0x1C1F26, 0xED7A7A, 0x7DD98C, 0xE8D06B, 0x6CA9E0, 0xE08BC7, 0x6CD1E0, 0xD6DAE2,
                   0x6D7687, 0xF29B9B, 0x9BE8A8, 0xF2E29B, 0x93C4F0, 0xF0AEDC, 0x9BE4F0, 0xF2F4F8]
        ),
        // 5.0 (17) readability: was 8 6272A4
        TerminalPalette(
            id: "dracula", name: "Dracula",
            background: 0x282A36, foreground: 0xF8F8F2,
            ansi: [0x21222C, 0xFF5555, 0x50FA7B, 0xF1FA8C, 0xBD93F9, 0xFF79C6, 0x8BE9FD, 0xF8F8F2,
                   0x6F7EAB, 0xFF6E6E, 0x69FF94, 0xFFFFA5, 0xD6ACFF, 0xFF92DF, 0xA4FFFF, 0xFFFFFF]
        ),
        // 5.0 (17) readability: was 1 BF616A, 5 B48EAD, 8 4C566A, 9 BF616A, 13 B48EAD
        TerminalPalette(
            id: "nord", name: "Nord",
            background: 0x2E3440, foreground: 0xD8DEE9,
            ansi: [0x3B4252, 0xCF8990, 0xA3BE8C, 0xEBCB8B, 0x81A1C1, 0xB691AF, 0x88C0D0, 0xE5E9F0,
                   0x7D89A2, 0xCF8990, 0xA3BE8C, 0xEBCB8B, 0x81A1C1, 0xB691AF, 0x8FBCBB, 0xECEFF4]
        ),
        // 5.0 (17) readability: was foreground ABB2BF, 1 E06C75, 8 5C6370, 9 E06C75
        TerminalPalette(
            id: "onedark", name: "One Dark",
            background: 0x282C34, foreground: 0xB2B9C5,
            ansi: [0x282C34, 0xE17079, 0x98C379, 0xE5C07B, 0x61AFEF, 0xC678DD, 0x56B6C2, 0xABB2BF,
                   0x77808F, 0xE17079, 0x98C379, 0xE5C07B, 0x61AFEF, 0xC678DD, 0x56B6C2, 0xFFFFFF]
        ),
        // 5.0 (17) readability: was foreground 839496, 1 DC322F, 4 268BD2, 5 D33682, 8 002B36, 9 CB4B16, 10 586E75, 11 657B83, 13 6C71C4
        TerminalPalette(
            id: "solarized", name: "Solarized Dark",
            background: 0x002B36, foreground: 0xA8B4B6,
            ansi: [0x073642, 0xE56663, 0x859900, 0xB58900, 0x3094DA, 0xDD629D, 0x2AA198, 0xEEE8D5,
                   0x668088, 0xE8652E, 0x78929A, 0x7B9199, 0x839496, 0x8488CD, 0x93A1A1, 0xFDF6E3]
        ),
        // 5.0 (17) readability: was 1 CC241D, 4 458588, 5 B16286, 9 FB4934
        TerminalPalette(
            id: "gruvbox", name: "Gruvbox Dark",
            background: 0x282828, foreground: 0xEBDBB2,
            ansi: [0x282828, 0xE8655F, 0x98971A, 0xD79921, 0x509B9E, 0xBE7C9A, 0x689D6A, 0xA89984,
                   0x928374, 0xFB5441, 0xB8BB26, 0xFABD2F, 0x83A598, 0xD3869B, 0x8EC07C, 0xEBDBB2]
        ),
        // 6.2 (10): the light themes (Settings ▸ General ▸ Appearance). Same floor on a light ground; there ANSI 7 and 15
        // ("white") are dark greys, not near-white — white text on a light background would be invisible.
        TerminalPalette(
            id: "sheepterm-light", name: "SheepTerm Light",
            background: 0xF7F8FA, foreground: 0x1E2128,
            ansi: [0x1E2128, 0xC0392B, 0x1E7D32, 0x8A6D00, 0x1F63B5, 0xA3348C, 0x087A8A, 0x5C6370,
                   0x7A8190, 0xCC3D30, 0x29803B, 0x7D6300, 0x2E71C4, 0xB3469C, 0x147B8D, 0x3B414D]
        ),
        // Solarized Light lifted to the floor like Solarized Dark was: text 586E75 → 44555B, 8 93A1A1 → 738484, the
        // accents darkened in lightness only.
        TerminalPalette(
            id: "solarized-light", name: "Solarized Light",
            background: 0xFDF6E3, foreground: 0x44555B,
            ansi: [0x073642, 0xD72724, 0x687700, 0x8D6A00, 0x2074B0, 0xCC2D7A, 0x207C76, 0x586E75,
                   0x738484, 0xC24815, 0x586E75, 0x5F737B, 0x637274, 0x6267C0, 0x647272, 0x073642]
        ),
    ]

    /// WCAG 2 contrast ratio of two sRGB colours (1…21).
    public static func contrast(_ a: UInt32, _ b: UInt32) -> Double {
        func channel(_ v: UInt32) -> Double {
            let c = Double(v & 0xFF) / 255
            return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        func luminance(_ rgb: UInt32) -> Double {
            0.2126 * channel(rgb >> 16) + 0.7152 * channel(rgb >> 8) + 0.0722 * channel(rgb)
        }
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }
}

// 6.2 (10): light themes and the Automatic default (Settings ▸ General ▸ Appearance).
public nonisolated extension TerminalPalette {
    /// The default terminal theme (6.2 (10)): SheepTerm on a dark app,
    /// SheepTerm Light on a light one. A theme picked by name stays put
    /// whatever the appearance. An older build reading "auto" finds no such
    /// theme and falls back to its first, SheepTerm — what it showed before.
    static let automaticID = "auto"
    static let lightDefaultID = "sheepterm-light"
    /// The background the highlight packs' fixed colours were picked on
    /// (SheepTerm's own).
    static let designBackground: UInt32 = 0x1E2128

    /// The palette a stored id means on a light or dark app.
    static func resolve(id: String?, dark: Bool) -> TerminalPalette {
        let id = id ?? automaticID
        if id == automaticID {
            let want = dark ? "sheepterm" : lightDefaultID
            return all.first { $0.id == want } ?? all[0]
        }
        return all.first { $0.id == id } ?? all[0]
    }

    /// A light background: dark text on it.
    var isLight: Bool { Self.luminance(background) > 0.5 }

    /// sRGB relative luminance (0…1), the measure `contrast` is built on.
    static func luminance(_ rgb: UInt32) -> Double {
        func channel(_ v: UInt32) -> Double {
            let c = Double(v & 0xFF) / 255
            return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(rgb >> 16) + 0.7152 * channel(rgb >> 8) + 0.0722 * channel(rgb)
    }

    /// A highlight colour picked against a dark ground, made to read on
    /// `background`. On a dark background it is returned as is (the fixed
    /// pack colours are the dark design). On a light one its lightness is
    /// lowered — hue and saturation kept, so a rule keeps its colour — until
    /// it stands out from `background` as much as it did from `designedOn`,
    /// held between 3:1 (a dim rule stays dim but legible) and 7:1.
    static func adapt(_ color: UInt32, designedOn: UInt32, to background: UInt32) -> UInt32 {
        guard luminance(background) > 0.5 else { return color }
        let target = min(max(contrast(color, designedOn), 3.0), 7.0)
        if contrast(color, background) >= target { return color }
        var (h, s, l) = hsl(color)
        var low = 0.0, high = l
        for _ in 0..<24 {
            let mid = (low + high) / 2
            if contrast(rgb(h, s, mid), background) >= target { low = mid } else { high = mid }
        }
        l = low
        return rgb(h, s, l)
    }

    static func hsl(_ c: UInt32) -> (Double, Double, Double) {
        let r = Double((c >> 16) & 0xFF) / 255, g = Double((c >> 8) & 0xFF) / 255, b = Double(c & 0xFF) / 255
        let mx = max(r, g, b), mn = min(r, g, b)
        let l = (mx + mn) / 2
        guard mx != mn else { return (0, 0, l) }
        let d = mx - mn
        let s = l > 0.5 ? d / (2 - mx - mn) : d / (mx + mn)
        var h: Double
        if mx == r { h = (g - b) / d + (g < b ? 6 : 0) } else if mx == g { h = (b - r) / d + 2 } else { h = (r - g) / d + 4 }
        h /= 6
        return (h, s, l)
    }

    static func rgb(_ h: Double, _ s: Double, _ l: Double) -> UInt32 {
        func hue(_ p: Double, _ q: Double, _ t0: Double) -> Double {
            var t = t0
            if t < 0 { t += 1 }
            if t > 1 { t -= 1 }
            if t < 1.0 / 6 { return p + (q - p) * 6 * t }
            if t < 1.0 / 2 { return q }
            if t < 2.0 / 3 { return p + (q - p) * (2.0 / 3 - t) * 6 }
            return p
        }
        let r, g, b: Double
        if s == 0 { r = l; g = l; b = l } else {
            let q = l < 0.5 ? l * (1 + s) : l + s - l * s
            let p = 2 * l - q
            r = hue(p, q, h + 1.0 / 3); g = hue(p, q, h); b = hue(p, q, h - 1.0 / 3)
        }
        func byte(_ v: Double) -> UInt32 { UInt32(max(0, min(255, (v * 255).rounded()))) }
        return byte(r) << 16 | byte(g) << 8 | byte(b)
    }
}
