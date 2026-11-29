import SwiftUI
import AppKit

/// The composer's text field: an `NSTextView`, because SwiftUI's field can't
/// draw a ghost suggestion after the caret or check spelling as you type.
/// It grows from one line to ten, then scrolls.
struct ComposerTextView: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var font: NSFont
    var color: NSColor
    /// The grey rest of a suggested word, drawn after the caret.
    var ghost: String?
    /// `nil` checks spelling in the language macOS detects; "off" disables it.
    var language: String?
    /// Bumped to move keyboard focus here.
    var focusToken: Int
    @Binding var height: CGFloat

    var onSubmit: () -> Void
    /// Tab: complete; returns whether it did anything.
    var onTab: () -> Bool
    /// → at the very end: accept the ghost.
    var onAcceptGhost: () -> Bool
    /// ↑ (-1) / ↓ (+1): walk the history; returns whether it did.
    var onHistory: (Int) -> Bool
    var onEscape: () -> Bool
    var onFiles: ([URL]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let textView = ComposerNSTextView()
        textView.delegate = context.coordinator
        textView.coordinator = context.coordinator
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticTextCompletionEnabled = false
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.registerForDraggedTypes([.fileURL])

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = false
        scroll.documentView = textView
        context.coordinator.textView = textView
        ComposerNSTextView.active = textView
        apply(to: textView)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scroll.documentView as? ComposerNSTextView else { return }
        apply(to: textView)
        if textView.string != text {
            textView.string = text
            textView.restyle()
            textView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
            context.coordinator.measure()
        }
        if context.coordinator.focusToken != focusToken {
            context.coordinator.focusToken = focusToken
            DispatchQueue.main.async { textView.window?.makeFirstResponder(textView) }
        }
    }

    private func apply(to textView: ComposerNSTextView) {
        textView.font = font
        textView.textColor = color
        textView.insertionPointColor = color
        textView.typingAttributes = [.font: font, .foregroundColor: color]
        textView.baseFont = font
        textView.baseColor = color
        textView.restyle()
        textView.placeholder = placeholder
        if textView.ghost != ghost {
            textView.ghost = ghost
            textView.needsDisplay = true
        }
        let spelling = language != "off"
        if textView.isContinuousSpellCheckingEnabled != spelling {
            textView.isContinuousSpellCheckingEnabled = spelling
        }
        if textView.language != language || !textView.languageApplied {
            textView.language = language
            textView.languageApplied = true
            // The checker's language is app-wide; only the composer uses it.
            let checker = NSSpellChecker.shared
            if let language, language != "off" {
                checker.automaticallyIdentifiesLanguages = false
                checker.setLanguage(language)
            } else {
                checker.automaticallyIdentifiesLanguages = true
            }
            if spelling { textView.checkTextInDocument(nil) }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposerTextView
        weak var textView: ComposerNSTextView?
        var focusToken = -1

        init(_ parent: ComposerTextView) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let textView else { return }
            parent.text = textView.string
            textView.restyle()
            measure()
        }

        /// Reports the height of the text (one line at least, ten at most).
        func measure() {
            guard let textView, let layout = textView.layoutManager, let container = textView.textContainer else { return }
            layout.ensureLayout(for: container)
            let line = layout.defaultLineHeight(for: parent.font)
            let used = max(layout.usedRect(for: container).height, line)
            let height = min(used, line * 10).rounded(.up)
            if abs(height - parent.height) > 0.5 {
                DispatchQueue.main.async { self.parent.height = height }
            }
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                let flags = NSApp.currentEvent?.modifierFlags ?? []
                if flags.contains(.shift) || flags.contains(.option) {
                    textView.insertText("\n", replacementRange: textView.selectedRange())
                } else {
                    parent.onSubmit()
                }
                return true
            case #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
                textView.insertText("\n", replacementRange: textView.selectedRange())
                return true
            case #selector(NSResponder.insertTab(_:)):
                _ = parent.onTab()
                return true
            case #selector(NSResponder.moveRight(_:)):
                let atEnd = textView.selectedRange() == NSRange(location: (textView.string as NSString).length, length: 0)
                return atEnd && parent.onAcceptGhost()
            case #selector(NSResponder.moveUp(_:)):
                return parent.onHistory(-1)
            case #selector(NSResponder.moveDown(_:)):
                return parent.onHistory(1)
            case #selector(NSResponder.cancelOperation(_:)):
                return parent.onEscape()
            default:
                return false
            }
        }
    }
}

/// Draws the placeholder and the ghost suggestion, corrects the nearest
/// misspelling on ⌥S, hands dropped files to the composer, and sets what
/// you write as its formatting codes will have it read.
final class ComposerNSTextView: NSTextView {
    weak var coordinator: ComposerTextView.Coordinator?
    /// The composer the Format menu acts on when none has the keyboard.
    static weak var active: ComposerNSTextView?
    static var target: ComposerNSTextView? {
        (NSApp.keyWindow?.firstResponder as? ComposerNSTextView) ?? active
    }
    var baseFont: NSFont = .systemFont(ofSize: 13)
    var baseColor: NSColor = .textColor
    /// Whether the text carries attributes of ours to take back off.
    private var styled = false
    var placeholder = ""
    var ghost: String?
    var language: String?
    var languageApplied = false

    private var spellLanguage: String? {
        guard let language, language != "off" else { return nil }
        return language
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font ?? .systemFont(ofSize: 13),
            .foregroundColor: (textColor ?? .secondaryLabelColor).withAlphaComponent(0.45),
        ]
        if string.isEmpty {
            NSAttributedString(string: placeholder, attributes: attrs).draw(at: NSPoint(x: 0, y: 0))
            return
        }
        // The ghost only makes sense with the caret at the very end.
        guard let ghost, !ghost.isEmpty, let layout = layoutManager, let container = textContainer,
              selectedRange() == NSRange(location: (string as NSString).length, length: 0) else { return }
        let end = (string as NSString).length
        let glyph = layout.glyphIndexForCharacter(at: max(end - 1, 0))
        let lineRect = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let charRect = layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
        let origin = NSPoint(x: charRect.maxX + textContainerOrigin.x, y: lineRect.minY + textContainerOrigin.y)
        NSAttributedString(string: ghost, attributes: attrs).draw(at: origin)
    }

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        if styled { typingAttributes = attributes(for: style(at: selectedRange().location)) }
        needsDisplay = true
    }

    override func becomeFirstResponder() -> Bool {
        Self.active = self
        return super.becomeFirstResponder()
    }

    // MARK: - Formatting

    private func attributes(for style: IRCStyle) -> [NSAttributedString.Key: Any] {
        var font = style.mono
            ? NSFont.monospacedSystemFont(ofSize: baseFont.pointSize - 1, weight: style.bold ? .semibold : .regular)
            : baseFont
        var traits: NSFontDescriptor.SymbolicTraits = []
        if style.bold, !style.mono { traits.insert(.bold) }
        if style.italic { traits.insert(.italic) }
        if !traits.isEmpty {
            let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(traits))
            font = NSFont(descriptor: descriptor, size: font.pointSize) ?? font
        }
        let colours = IRCPalette.colours(for: style)
        var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: colours.foreground ?? baseColor]
        if let background = colours.background { attributes[.backgroundColor] = background }
        if style.underline { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        if style.strike { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        return attributes
    }

    /// The formatting in force at a UTF-16 offset: what typing there takes.
    private func style(at location: Int) -> IRCStyle {
        var style = IRCStyle()
        var offset = 0
        for token in MessageFormatter.tokens(string) {
            offset += (token.text as NSString).length
            if token.isCode ? offset > location : offset >= location { return token.isCode ? style : token.style }
            style = token.style
        }
        return style
    }

    /// Sets the text as its codes say, and the codes themselves out of
    /// sight. The string keeps them: it is what gets sent.
    func restyle() {
        guard let storage = textStorage, !hasMarkedText() else { return }
        let hasCodes = string.contains(where: IRCCode.all.contains)
        guard hasCodes || styled else { return }
        styled = hasCodes
        storage.beginEditing()
        storage.setAttributes([.font: baseFont, .foregroundColor: baseColor],
                              range: NSRange(location: 0, length: storage.length))
        var location = 0
        for token in MessageFormatter.tokens(string) {
            let range = NSRange(location: location, length: (token.text as NSString).length)
            location = NSMaxRange(range)
            guard NSMaxRange(range) <= storage.length else { break }
            if token.isCode {
                storage.addAttributes([.font: NSFont.systemFont(ofSize: 0.01), .foregroundColor: NSColor.clear], range: range)
            } else if token.style != IRCStyle() {
                storage.addAttributes(attributes(for: token.style), range: range)
            }
        }
        storage.endEditing()
        typingAttributes = attributes(for: style(at: selectedRange().location))
        coordinator?.measure()
    }

    private func replaceSelection(with text: String, selecting inner: NSRange? = nil) {
        window?.makeFirstResponder(self)
        insertText(text, replacementRange: selectedRange())
        if let inner { setSelectedRange(inner) }
    }

    /// A style code: at the caret it starts (or ends) the style for what you
    /// type next; around a selection it styles just that.
    func toggleFormat(_ code: String) {
        let range = selectedRange()
        guard range.length > 0 else { return replaceSelection(with: code) }
        let selected = (string as NSString).substring(with: range)
        replaceSelection(with: code + selected + code,
                         selecting: NSRange(location: range.location + (code as NSString).length, length: range.length))
    }

    /// A numbered colour for the selection or for what's typed next; nil
    /// goes back to the ink.
    func applyColour(_ index: Int?) {
        let range = selectedRange()
        let text = string as NSString
        let selected = text.substring(with: range)
        let after = text.substring(from: NSMaxRange(range))
        // A digit right after a colour code would be read as part of it:
        // an empty pair of bolds keeps them apart.
        func guarded(_ code: String, before next: String) -> String {
            let chars = Array(next.prefix(2))
            let digit = chars.first.map { $0.isASCII && $0.isNumber } ?? false
            let comma = code.count > 1 && chars.count == 2 && chars[0] == "," && chars[1].isASCII && chars[1].isNumber
            return code + (digit && code.count == 1 || comma ? IRCCode.bold + IRCCode.bold : "")
        }
        guard let index else {
            let kept = MessageFormatter.tokens(selected)
                .filter { !($0.isCode && ($0.text.hasPrefix("\u{03}") || $0.text.hasPrefix("\u{04}"))) }
                .map(\.text).joined()
            return replaceSelection(with: guarded(IRCCode.colour, before: kept + after) + kept)
        }
        let open = IRCCode.colour + String(format: "%02d", index)
        guard range.length > 0 else { return replaceSelection(with: guarded(open, before: after)) }
        let start = guarded(open, before: selected)
        replaceSelection(with: start + selected + guarded(IRCCode.colour, before: after),
                         selecting: NSRange(location: range.location + (start as NSString).length, length: range.length))
    }

    /// Takes the codes out of the selection; at the caret, ends every style.
    func clearFormat() {
        let range = selectedRange()
        guard range.length > 0 else { return replaceSelection(with: IRCCode.reset) }
        let plain = MessageFormatter.plain((string as NSString).substring(with: range))
        replaceSelection(with: plain, selecting: NSRange(location: range.location, length: (plain as NSString).length))
    }

    override func keyDown(with event: NSEvent) {
        // ⌥S: replace the misspelt word nearest the caret with the top guess.
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .option,
           event.charactersIgnoringModifiers?.lowercased() == "s" {
            correctNearestMisspelling()
            return
        }
        super.keyDown(with: event)
    }

    private func correctNearestMisspelling() {
        let checker = NSSpellChecker.shared
        let text = string as NSString
        let caret = selectedRange().location
        var best: NSRange?
        var start = 0
        while start < text.length {
            let range = checker.checkSpelling(of: string, startingAt: start, language: spellLanguage, wrap: false,
                                              inSpellDocumentWithTag: spellCheckerDocumentTag, wordCount: nil)
            guard range.location != NSNotFound, range.length > 0 else { break }
            if best.map({ abs($0.location - caret) > abs(range.location - caret) }) ?? true { best = range }
            start = NSMaxRange(range)
        }
        guard let range = best,
              let guess = checker.guesses(forWordRange: range, in: string, language: spellLanguage,
                                          inSpellDocumentWithTag: spellCheckerDocumentTag)?.first else {
            NSSound.beep()
            return
        }
        if shouldChangeText(in: range, replacementString: guess) {
            replaceCharacters(in: range, with: guess)
            didChangeText()
        }
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                         options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else { return super.performDragOperation(sender) }
        coordinator?.parent.onFiles(urls)
        return true
    }
}

/// The Format menu's entries, in the menu bar and beside the composer.
struct FormatMenuItems: View {
    static let colours: [(Int, String)] = [
        (4, "Red"), (7, "Orange"), (8, "Yellow"), (9, "Lime"), (3, "Green"), (10, "Teal"), (11, "Cyan"),
        (12, "Blue"), (2, "Navy"), (6, "Purple"), (13, "Pink"), (5, "Maroon"), (1, "Black"), (14, "Grey"),
        (15, "Silver"), (0, "White"),
    ]

    private static func swatch(_ index: Int) -> NSImage {
        let image = NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
            let dot = NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1))
            IRCPalette.swatch(index).setFill()
            dot.fill()
            NSColor.separatorColor.setStroke()
            dot.stroke()
            return true
        }
        image.isTemplate = false
        return image
    }

    var body: some View {
        Button("Bold") { ComposerNSTextView.target?.toggleFormat(IRCCode.bold) }
            .keyboardShortcut("b")
        Button("Italic") { ComposerNSTextView.target?.toggleFormat(IRCCode.italic) }
            .keyboardShortcut("i")
        Button("Underline") { ComposerNSTextView.target?.toggleFormat(IRCCode.underline) }
            .keyboardShortcut("u")
        Button("Strikethrough") { ComposerNSTextView.target?.toggleFormat(IRCCode.strike) }
            .keyboardShortcut("x", modifiers: [.command, .shift])
        Button("Monospace") { ComposerNSTextView.target?.toggleFormat(IRCCode.mono) }
        Menu("Colour") {
            ForEach(Self.colours, id: \.0) { index, name in
                Button { ComposerNSTextView.target?.applyColour(index) } label: {
                    Label { Text(LocalizedStringKey(name)) } icon: { Image(nsImage: Self.swatch(index)) }
                }
            }
            Divider()
            Button("Default Colour") { ComposerNSTextView.target?.applyColour(nil) }
        }
        Divider()
        Button("Clear Formatting") { ComposerNSTextView.target?.clearFormat() }
    }
}
