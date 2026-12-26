import AppKit
import GlassCrewCore

enum ComposerMentions {
    // If a member is named "alpha", an earlier "alpha-test" must never
    // steal Return just because the broader substring also matched.
    static func candidates(in members: [AgentConfig], matching query: String) -> [AgentConfig] {
        guard !query.isEmpty else { return members }
        return members.compactMap { member -> (AgentConfig, Int)? in
            let handle = member.handle.lowercased()
            let name = member.name.lowercased().replacingOccurrences(of: " ", with: "")
            if handle == query { return (member, 0) }
            if name == query { return (member, 1) }
            if handle.hasPrefix(query) || name.hasPrefix(query) { return (member, 2) }
            if handle.contains(query) || name.contains(query) { return (member, 3) }
            return nil
        }.sorted { $0.1 < $1.1 }.map(\.0)
    }
}

extension ComposerCaret {
    func query(in text: String, limit: Int?) -> String? {
        switch self {
        case .unavailable: return nil
        case .end: return MessageSyntax.completionQuery(in: text, maximumCandidateLength: limit)
        case let .at(offset):
            guard offset > 0, let index = Range(NSRange(location: offset, length: 0), in: text)?.lowerBound,
                  index < text.endIndex else { return nil }
            // Do not divide an existing handle or the domain in an email.
            let next = text[index]
            if next.isASCII && (next.isLetter || next.isNumber || next == "-" || next == "_") { return nil }
            if next == ".", let after = text[text.index(after: index)...].first,
               after.isASCII && (after.isNumber || after.isLetter) { return nil }
            // Moving the caret in an ordinary long document should not allocate
            // a copy of everything before it. Only expand possible candidates.
            let prefix = text[..<index]
            if let limit, limit < Int.max,
               !prefix.unicodeScalars.suffix(limit + 1).contains(where: { $0 == "@" || $0 == "＠" }) { return nil }
            return MessageSyntax.completionQuery(in: String(prefix), maximumCandidateLength: limit)
        }
    }
}

extension ComposerDrafts.Draft {
    /// Keep the local edit in AppKit's undo history, including the original
    /// fullwidth marker and surrounding text. Never rebuild a whole draft.
    func completeMention(with handle: String) {
        guard let coordinator, coordinator.owner.source === self, let editor = coordinator.editor,
              query != nil, ComposerCaret(in: editor) == caret, caret != .unavailable,
              ComposerTextView.identical(editor.string, text),
              let end = Range(editor.selectedRange(), in: text)?.lowerBound,
              let at = text[..<end].lastIndex(where: { $0 == "@" || $0 == "＠" }) else { return }
        var upper = end
        var separator: Character = " "
        if end < text.endIndex, text[end] == " " || text[end] == "　" {
            separator = text[end]
            upper = text.index(after: end)
        }
        let range = NSRange(at..<upper, in: text)
        editor.breakUndoCoalescing()
        editor.insertText("@\(handle)\(separator)", replacementRange: range)
        editor.breakUndoCoalescing()
    }
}
