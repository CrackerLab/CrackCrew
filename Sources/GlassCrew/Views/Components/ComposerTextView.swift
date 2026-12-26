import AppKit
import SwiftUI

/// The end-of-document hot path never converts an offset or copies a prefix.
/// AppKit offsets inside the draft are UTF-16 offsets, not character counts.
enum ComposerCaret: Equatable {
    case end, at(Int), unavailable

    @MainActor init(in editor: NSTextView) {
        let selection = editor.selectedRange()
        guard selection.length == 0, selection.location != NSNotFound, !editor.hasMarkedText(),
              editor.selectedRanges.count == 1, let length = editor.textStorage?.length,
              selection.location <= length else { self = .unavailable; return }
        self = selection.location == length ? .end : .at(selection.location)
    }
}

/// Programmatic edits (including mouse clicks) must reach the active native
/// editor before the next keystroke. The draft holds only a weak coordinator.
@MainActor protocol ComposerTextSource: AnyObject {
    var text: String { get }
    var coordinator: ComposerTextView.Coordinator? { get set }
    var caret: ComposerCaret { get }
    func moveCaret(to caret: ComposerCaret)
    func receive(_ text: String, needsLayout: Bool, caret: ComposerCaret)
}

/// NSTextField measures the whole document several times per SwiftUI layout proposal.
/// Keep a single native editing buffer and measure only the portion that can be visible.
struct ComposerTextView: NSViewRepresentable {
    enum Command { case up, down, acceptMention, dismiss, submit }
    @Binding var text: String
    let placeholder: String
    var source: (any ComposerTextSource)? = nil
    let command: (Command) -> Bool

    private static let font = NSFont.systemFont(ofSize: 13.5)
    private static let lineHeight = ceil(NSLayoutManager().defaultLineHeight(for: font))

    // Swift String equality treats canonically equivalent spellings as equal.
    // Native edits must preserve the exact spelling, e.g. for file names or code.
    static func identical(_ lhs: String, _ rhs: String) -> Bool {
        (lhs as NSString).isEqual(to: rhs)
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        // Plain input needs a single layout manager. Keeping TextKit 1 here
        // reduces the cost of editing or restoring a long draft while replies
        // arrive. Use the native input client for marked text and undo.
        let editor = NSTextView(usingTextLayoutManager: false)
        editor.autoresizingMask = [.width]
        editor.drawsBackground = false
        editor.isRichText = false
        editor.importsGraphics = false
        editor.allowsUndo = true
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticLinkDetectionEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.minSize = NSSize(width: 0, height: Self.lineHeight)
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.textContainerInset = .zero
        editor.textContainer?.lineFragmentPadding = 0
        editor.textContainer?.widthTracksTextView = true
        editor.textContainer?.containerSize = NSSize(width: 240, height: CGFloat.greatestFiniteMagnitude)
        editor.font = Self.font
        editor.textColor = .labelColor
        editor.insertionPointColor = .controlAccentColor
        editor.setAccessibilityHelp("回车发送，按住 Shift 再回车换行。")
        editor.delegate = context.coordinator
        context.coordinator.editor = editor
        scroll.documentView = editor
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        if let prior = coordinator.owner.source, prior !== source, prior.coordinator === coordinator {
            prior.coordinator = nil
        }
        coordinator.owner = self
        source?.coordinator = coordinator
        guard let editor = scroll.documentView as? NSTextView else { return }
        editor.setAccessibilityLabel(placeholder)
        coordinator.applyExternalText()
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        if let source = coordinator.owner.source, source.coordinator === coordinator {
            source.coordinator = nil
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        let width = max(1, proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 240)
        let current = source?.text ?? text
        return CGSize(width: width, height: Self.visibleHeight(for: current, width: width))
    }

    private static func visibleHeight(for text: String, width: CGFloat) -> CGFloat {
        let upper = Self.lineHeight * 6
        // A long paste must never trigger full string drawing for each proposed width.
        if text.utf8.count > 4096 || text.prefix(1024).containsSixBreaks {
            return upper
        }
        let sample = text.isEmpty ? " " : text + (text.last?.isNewline == true ? " " : "")
        let measured = (sample as NSString).boundingRect(
            with: NSSize(width: width, height: upper),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: Self.font]
        )
        return min(upper, max(Self.lineHeight, ceil(measured.height)))
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var owner: ComposerTextView
        var syncedText = ""
        var lastMeasurement: CGSize?
        let undo = UndoManager()
        weak var editor: NSTextView?
        private var changingExternally = false

        init(_ owner: ComposerTextView) {
            self.owner = owner
            super.init()
            // AppKit can update text storage during undo/redo without sending the usual
            // delegate notification. Do not let Return submit the pre-undo draft.
            for name: Notification.Name in [.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
                NotificationCenter.default.addObserver(self, selector: #selector(undoDidChange(_:)),
                                                       name: name, object: undo)
            }
        }

        @objc private func undoDidChange(_ notification: Notification) {
            if let editor { sync(editor) }
        }

        func undoManager(for view: NSTextView) -> UndoManager? { undo }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            sync(editor)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView, !changingExternally,
                  let source = owner.source, source.coordinator === self,
                  editor.textStorage?.length == syncedText.utf16.count else { return }
            source.moveCaret(to: ComposerCaret(in: editor))
        }

        private func sync(_ editor: NSTextView) {
            let value = editor.string
            guard !ComposerTextView.identical(value, syncedText) else { return }
            let old = syncedText
            syncedText = value
            guard let source = owner.source else { owner.text = value; return }
            let resize = needsResize(from: old, to: value)
            source.receive(value, needsLayout: resize, caret: ComposerCaret(in: editor))
        }

        // Replacements from completion and failure recovery use the same visible
        // height rule as typing. The editor may be unattached or mid-composition.
        func needsResize(from old: String, to value: String, external: Bool = false) -> Bool {
            guard let editor, !external || !editor.hasMarkedText(),
                  let width = editor.enclosingScrollView?.contentSize.width,
                  width.isFinite, width > 1 else {
                lastMeasurement = nil
                return true
            }
            let previous = lastMeasurement.flatMap { $0.width == width ? $0.height : nil }
                ?? ComposerTextView.visibleHeight(for: old, width: width)
            let height = ComposerTextView.visibleHeight(for: value, width: width)
            lastMeasurement = CGSize(width: width, height: height)
            return previous != height
        }

        func applyExternalText(measured: Bool = false) {
            guard let editor else { return }
            // Preserve composing ranges and selections through unrelated updates.
            let text = owner.source?.text ?? owner.text
            guard !editor.hasMarkedText(), !ComposerTextView.identical(text, syncedText) else { return }
            changingExternally = true
            defer { changingExternally = false }
            syncedText = text
            if !measured { lastMeasurement = nil }
            // Completion and attachments often extend a large existing draft.
            // Change just the suffix when the native prefix is byte-for-byte
            // identical. Replacing the full string invalidates every line.
            if let storage = editor.textStorage, storage.length > 0,
               text.utf16.count > storage.length,
               (text as NSString).range(of: storage.string, options: [.anchored, .literal]).location == 0 {
                let end = storage.length
                let suffix = (text as NSString).substring(from: end)
                storage.replaceCharacters(in: NSRange(location: end, length: 0), with: suffix)
            } else {
                editor.string = text
            }
            let length = editor.textStorage?.length ?? 0
            let position: Int
            if case let .at(offset) = owner.source?.caret, offset <= length {
                position = offset
            } else {
                position = length
            }
            let range = NSRange(location: position, length: 0)
            editor.setSelectedRange(range)
            editor.scrollRangeToVisible(range)
            undo.removeAllActions()
        }

        func textView(_ editor: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard !editor.hasMarkedText() else { return false }
            let caret = ComposerCaret(in: editor)
            owner.source?.moveCaret(to: caret)
            let flags = NSApp.currentEvent?.modifierFlags ?? []
            if selector == #selector(NSResponder.insertNewline(_:)) {
                if flags.contains(.shift) || flags.contains(.option) {
                    editor.insertNewlineIgnoringFieldEditor(nil)
                    return true
                }
                return owner.command(.submit)
            }
            guard flags.intersection([.control, .command, .option, .shift]).isEmpty,
                  caret == .end || (caret != .unavailable && owner.source != nil) else { return false }
            switch selector {
            case #selector(NSResponder.moveUp(_:)): return owner.command(.up)
            case #selector(NSResponder.moveDown(_:)): return owner.command(.down)
            case #selector(NSResponder.insertTab(_:)): return owner.command(.acceptMention)
            case #selector(NSResponder.cancelOperation(_:)): return owner.command(.dismiss)
            default: return false
            }
        }
    }
}

private extension Substring {
    var containsSixBreaks: Bool {
        var count = 0
        for c in self where c.isNewline {
            count += 1
            if count == 6 { return true }
        }
        return false
    }
}
