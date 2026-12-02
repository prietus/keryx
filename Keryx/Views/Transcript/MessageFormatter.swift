import SwiftUI

/// A message body ready to set: styled text plus the links it cites.
struct FormattedMessage {
    var text: AttributedString
    var links: [URL]
}

/// A colour named by a formatting code: one of the 99 numbered ones, or RGB.
enum IRCColour: Equatable {
    case indexed(Int)
    case rgb(UInt32)
}

/// The formatting in force over a stretch of IRC text.
struct IRCStyle: Equatable {
    var bold = false, italic = false, underline = false, strike = false, mono = false, reverse = false
    var foreground: IRCColour?
    var background: IRCColour?
}

/// A stretch of IRC text: either what's read, or a formatting code (with the
/// digits of a colour) that only changes how what follows is set.
struct IRCToken: Equatable {
    var text: String
    var style: IRCStyle
    var isCode: Bool
}

/// The formatting codes, as the composer writes them.
enum IRCCode {
    static let bold = "\u{02}", italic = "\u{1D}", underline = "\u{1F}", strike = "\u{1E}"
    static let mono = "\u{11}", colour = "\u{03}", reset = "\u{0F}"
    static let all: Set<Character> = ["\u{02}", "\u{1D}", "\u{1F}", "\u{1E}", "\u{11}", "\u{16}", "\u{0F}", "\u{03}", "\u{04}"]
}

/// The numbered colours (0–15 from mIRC, 16–98 the extended table) and how
/// they're set on the page: as sent over a background of their own, and
/// pulled towards the ink until they read when they sit on the paper.
enum IRCPalette {
    static let table: [UInt32] = [
        0xFFFFFF, 0x000000, 0x00007F, 0x009300, 0xFF0000, 0x7F0000, 0x9C009C, 0xFC7F00,
        0xFFFF00, 0x00FC00, 0x009393, 0x00FFFF, 0x0000FC, 0xFF00FF, 0x7F7F7F, 0xD2D2D2,
        0x470000, 0x472100, 0x474700, 0x324700, 0x004700, 0x00472C, 0x004747, 0x002747, 0x000047, 0x2E0047, 0x470047, 0x47002A,
        0x740000, 0x743A00, 0x747400, 0x517400, 0x007400, 0x007449, 0x007474, 0x004074, 0x000074, 0x4B0074, 0x740074, 0x740045,
        0xB50000, 0xB56300, 0xB5B500, 0x7DB500, 0x00B500, 0x00B571, 0x00B5B5, 0x0063B5, 0x0000B5, 0x7500B5, 0xB500B5, 0xB5006B,
        0xFF0000, 0xFF8C00, 0xFFFF00, 0xB2FF00, 0x00FF00, 0x00FFA0, 0x00FFFF, 0x008CFF, 0x0000FF, 0xA500FF, 0xFF00FF, 0xFF0098,
        0xFF5959, 0xFFB459, 0xFFFF71, 0xCFFF60, 0x6FFF6F, 0x65FFC9, 0x6DFFFF, 0x59B4FF, 0x5959FF, 0xC459FF, 0xFF66FF, 0xFF59BC,
        0xFF9C9C, 0xFFD39C, 0xFFFF9C, 0xE2FF9C, 0x9CFF9C, 0x9CFFDB, 0x9CFFFF, 0x9CD3FF, 0x9C9CFF, 0xDC9CFF, 0xFF9CFF, 0xFF94D3,
        0x000000, 0x131313, 0x282828, 0x363636, 0x4D4D4D, 0x656565, 0x818181, 0x9F9F9F, 0xBCBCBC, 0xE2E2E2, 0xFFFFFF,
    ]

    static func rgb(_ colour: IRCColour?) -> UInt32? {
        switch colour {
        case .indexed(let n): table.indices.contains(n) ? table[n] : nil
        case .rgb(let value): value & 0xFFFFFF
        case nil: nil
        }
    }

    private static func channels(_ hex: UInt32) -> (Double, Double, Double) {
        (Double((hex >> 16) & 0xFF) / 255, Double((hex >> 8) & 0xFF) / 255, Double(hex & 0xFF) / 255)
    }

    static func luminance(_ hex: UInt32) -> Double {
        func linear(_ c: Double) -> Double { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        let (r, g, b) = channels(hex)
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }

    static func contrast(_ a: UInt32, _ b: UInt32) -> Double {
        let (hi, lo) = (max(luminance(a), luminance(b)), min(luminance(a), luminance(b)))
        return (hi + 0.05) / (lo + 0.05)
    }

    /// `colour` mixed towards `ink` just enough to read on `paper`.
    static func legible(_ colour: UInt32, on paper: UInt32, ink: UInt32) -> UInt32 {
        let (r, g, b) = channels(colour), (ir, ig, ib) = channels(ink)
        for step in 0...10 {
            let t = Double(step) / 10
            func mix(_ a: Double, _ b: Double) -> UInt32 { UInt32(((a + (b - a) * t) * 255).rounded()) }
            let mixed = mix(r, ir) << 16 | mix(g, ig) << 8 | mix(b, ib)
            if contrast(mixed, paper) >= 3 { return mixed }
        }
        return ink
    }

    /// What a style's colours come to, as hex, for a page of `paper` and `ink`.
    static func resolve(_ style: IRCStyle, paper: UInt32, ink: UInt32) -> (foreground: UInt32?, background: UInt32?) {
        var fg = rgb(style.foreground), bg = rgb(style.background)
        if style.reverse { (fg, bg) = (bg ?? paper, fg ?? ink) }
        if let bg {
            // Over its own background a colour is shown as sent; the default
            // ink gives way to whichever of black and white reads on it.
            return (fg ?? (luminance(bg) > 0.4 ? 0x000000 : 0xFFFFFF), bg)
        }
        return (fg.map { legible($0, on: paper, ink: ink) }, nil)
    }

    private static func dynamic(_ pick: @escaping @Sendable (UInt32, UInt32) -> UInt32?) -> NSColor {
        NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let inks = Palette.theme.inks(dark: dark)
            let hex = pick(inks.paper, inks.ink) ?? inks.ink
            let (r, g, b) = channels(hex)
            return NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
        }
    }

    /// The style's colours for the current theme; nil where it has none.
    static func colours(for style: IRCStyle) -> (foreground: NSColor?, background: NSColor?) {
        guard style.foreground != nil || style.background != nil || style.reverse else { return (nil, nil) }
        let hasBackground = style.background != nil || style.reverse
        return (dynamic { resolve(style, paper: $0, ink: $1).foreground },
                hasBackground ? dynamic { resolve(style, paper: $0, ink: $1).background } : nil)
    }

    /// A numbered colour as a swatch shows it: as sent.
    static func swatch(_ index: Int) -> NSColor {
        let (r, g, b) = channels(table[index])
        return NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
    }
}

/// Turns IRC text into typeset text. Bold, italic, underline, strikethrough,
/// monospace and reverse codes are honoured, and so are colours unless
/// they're turned off in Settings. Links are set in blue pencil.
enum MessageFormatter {
    /// Settings → Reading. Off, everything is set in the one ink.
    nonisolated(unsafe) static var showColours = true

    static func plain(_ raw: String) -> String {
        tokens(raw).filter { !$0.isCode }.map(\.text).joined()
    }

    /// `raw` cut into what's read and the codes between, in order: joined,
    /// the tokens give `raw` back.
    static func tokens(_ raw: String) -> [IRCToken] {
        var out: [IRCToken] = []
        var style = IRCStyle()
        var current = ""
        var chars = Array(raw)[...]
        func flush() {
            if !current.isEmpty { out.append(IRCToken(text: current, style: style, isCode: false)) }
            current = ""
        }
        while let c = chars.popFirst() {
            guard IRCCode.all.contains(c) else {
                current.append(c)
                continue
            }
            flush()
            var code = String(c)
            switch c {
            case "\u{02}": style.bold.toggle()
            case "\u{1D}": style.italic.toggle()
            case "\u{1F}": style.underline.toggle()
            case "\u{1E}": style.strike.toggle()
            case "\u{11}": style.mono.toggle()
            case "\u{16}": style.reverse.toggle()
            case "\u{0F}": style = IRCStyle()
            case "\u{03}":
                // \x03[fg[,bg]] — up to two digits each; 99 is "the default".
                func number() -> Int? {
                    var digits = ""
                    while digits.count < 2, let d = chars.first, d.isASCII, d.isNumber { digits.append(chars.removeFirst()) }
                    code += digits
                    return Int(digits)
                }
                func colour(_ n: Int) -> IRCColour? { n == 99 ? nil : .indexed(n) }
                if let fg = number() {
                    style.foreground = colour(fg)
                    if chars.first == ",", let next = chars.dropFirst().first, next.isASCII, next.isNumber {
                        code.append(chars.removeFirst())
                        if let bg = number() { style.background = colour(bg) }
                    }
                } else {
                    style.foreground = nil
                    style.background = nil
                }
            default:
                // \x04RRGGBB[,RRGGBB]
                func hex() -> IRCColour? {
                    guard chars.count >= 6, chars.prefix(6).allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
                    let digits = String(chars.prefix(6))
                    chars.removeFirst(6)
                    code += digits
                    return UInt32(digits, radix: 16).map(IRCColour.rgb)
                }
                if let fg = hex() {
                    style.foreground = fg
                    if chars.first == ",", chars.dropFirst().prefix(6).count == 6,
                       chars.dropFirst().prefix(6).allSatisfy({ $0.isASCII && $0.isHexDigit }) {
                        code.append(chars.removeFirst())
                        style.background = hex()
                    }
                } else {
                    style.foreground = nil
                    style.background = nil
                }
            }
            out.append(IRCToken(text: code, style: style, isCode: true))
        }
        flush()
        return out
    }

    /// `channels` makes channel names links too, where a click can join them.
    static func format(_ raw: String, size: CGFloat, highlight: String? = nil, channels: Bool = false) -> FormattedMessage {
        var text = AttributedString()
        for token in tokens(raw) where !token.isCode {
            let style = token.style
            var run = AttributedString(token.text)
            var font: Font = style.mono
                ? .system(size: size - 1, design: .monospaced)
                : .system(size: size, weight: style.bold ? .semibold : .regular, design: Typeset.design)
            if style.italic { font = font.italic() }
            run.font = font
            if style.underline { run.underlineStyle = .single }
            if style.strike { run.strikethroughStyle = .single }
            if showColours {
                let colours = IRCPalette.colours(for: style)
                if let foreground = colours.foreground { run.foregroundColor = Color(nsColor: foreground) }
                if let background = colours.background { run.backgroundColor = Color(nsColor: background) }
            }
            text += run
        }
        let plain = String(text.characters)
        let found = MessageLinks.detect(in: plain)
        for match in found {
            let start = plain.distance(from: plain.startIndex, to: match.range.lowerBound)
            let length = plain.distance(from: match.range.lowerBound, to: match.range.upperBound)
            let lower = text.characters.index(text.startIndex, offsetBy: start)
            let upper = text.characters.index(lower, offsetBy: length)
            text[lower..<upper].link = match.url
            text[lower..<upper].foregroundColor = Palette.bluePencil
        }
        let links = found.map(\.url)
        if channels {
            for match in MessageLinks.channels(in: plain) where !found.contains(where: { $0.range.overlaps(match.range) }) {
                let start = plain.distance(from: plain.startIndex, to: match.range.lowerBound)
                let length = plain.distance(from: match.range.lowerBound, to: match.range.upperBound)
                let lower = text.characters.index(text.startIndex, offsetBy: start)
                let upper = text.characters.index(lower, offsetBy: length)
                text[lower..<upper].link = MessageLinks.channelURL(match.name)
                text[lower..<upper].foregroundColor = Palette.bluePencil
            }
        }
        if let highlight, !highlight.isEmpty {
            var search = text.startIndex..<text.endIndex
            while let range = text[search].range(of: highlight, options: [.caseInsensitive, .diacriticInsensitive]) {
                text[range].backgroundColor = Palette.bluePencil.opacity(0.18)
                search = range.upperBound..<text.endIndex
            }
        }
        return FormattedMessage(text: text, links: links)
    }
}
