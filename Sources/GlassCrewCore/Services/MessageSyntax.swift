import Foundation

/// Lexical rules shared by the editor, dispatcher, plan parser and watchdog.
/// The original message is always kept intact for display and for the selected recipient.
public enum MessageSyntax {
    struct Markdown {
        private var fence: (Character, Int)?
        private var ticks = 0

        /// nil denotes a literal block. Inline code becomes a non-whitespace placeholder.
        mutating func prose(_ line: Substring) -> String? {
            let row = line.drop(while: { $0 == " " })
            let indented = line.prefix(4).allSatisfy { $0 == " " } && line.prefix(4).count == 4
            if let (marker, length) = fence {
                let n = row.prefix(while: { $0 == marker }).count
                if !indented && n >= length && row.dropFirst(n).allSatisfy(\.isWhitespace) { fence = nil }
                return nil
            }
            guard !indented, row.first != "\t", row.first != ">" else { return nil }
            if let first = row.first, first == "`" || first == "~" {
                let length = row.prefix(while: { $0 == first }).count
                if length >= 3 {
                    fence = (first, length)
                    ticks = 0
                    return nil
                }
            }
            if row.isEmpty { ticks = 0; return "" }
            if !line.contains("`") { return ticks == 0 ? String(line) : nil }
            var output = ""
            var i = line.startIndex
            while i < line.endIndex {
                if line[i] == "`" {
                    let n = line[i...].prefix(while: { $0 == "`" }).count
                    if ticks == 0 { ticks = n; output.append("·") }
                    else if ticks == n { ticks = 0 }
                    i = line.index(i, offsetBy: n)
                } else {
                    if ticks == 0 { output.append(line[i]) }
                    i = line.index(after: i)
                }
            }
            return output
        }
    }

    static func prose(_ text: String) -> String {
        var markdown = Markdown()
        return text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { markdown.prose($0) ?? "·" }.joined(separator: "\n")
    }

    private static let mention = try! NSRegularExpression(
        pattern: #"(?:^|(?<=[\s,，、;；:：!?！？。()（）*]|[\p{Han}]))[@＠]([a-zA-Z0-9_\-\p{Han}]*)"#
    )
    private static let han = CharacterSet(charactersIn: "\u{3400}"..."\u{9fff}")
    private static let broadcastNames: Set<String> = ["all", "所有人", "全体"]

    private static func tokens(_ text: String) -> [(word: String, leading: Bool, atEnd: Bool)] {
        guard text.contains("@") || text.contains("＠") else { return [] }
        let clean = prose(text)
        let ns = clean as NSString
        let marker = ns.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.inverted).location
        return mention.matches(in: clean, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            let word = ns.substring(with: match.range(at: 1)).lowercased()
            let end = NSMaxRange(match.range)
            // Chinese local parts can be immediately adjacent to @ in email addresses.
            if end < ns.length && ns.character(at: end) == 46 && end + 1 < ns.length,
               let next = Unicode.Scalar(ns.character(at: end + 1)), next.isASCII,
               CharacterSet.alphanumerics.contains(next) { return nil }
            return (word, match.range.location == marker, end == ns.length)
        }
    }

    public static func completionQuery(in text: String, maximumCandidateLength: Int? = nil) -> String? {
        // No completion can match more scalars than the largest candidate. Do
        // not repeatedly scan an entire pasted paragraph without separators.
        // Routing on send is deliberately independent of this display hint.
        var scanned = 0
        for scalar in text.unicodeScalars.reversed() {
            if scalar == "@" || scalar == "＠" {
                // The matcher needs one preceding scalar. If a long paste has
                // no Markdown delimiters, avoid parsing every unrelated mention
                // and paragraph on every key. Uncertain cases use the full lexer.
                let input: String
                if text.utf8.count > 256 && isPlainProse(text) {
                    input = String(text.unicodeScalars.suffix(scanned + 2))
                } else {
                    input = text
                }
                guard let token = tokens(input).last, token.atEnd, !broadcastNames.contains(token.word) else { return nil }
                return token.word
            }
            if let maximumCandidateLength, scanned >= maximumCandidateLength { return nil }
            switch scalar.value {
            case 48...57, 65...90, 97...122, 45, 95: break
            default: guard !scalar.isASCII && scalar.properties.isIdeographic else { return nil }
            }
            scanned += 1
        }
        return nil
    }

    private static func isPlainProse(_ text: String) -> Bool {
        text.utf8.withContiguousStorageIfAvailable { bytes in
            var spaces = 0
            for byte in bytes {
                switch byte {
                case 0x60, 0x7E, 0x3E, 0x09: return false // backtick, tilde, block quote or tab
                case 0x20:
                    spaces += 1
                    if spaces == 4 { return false }
                default: spaces = 0
                }
            }
            return true
        } ?? false
    }

    public static func requestsBroadcast(_ text: String) -> Bool {
        guard let first = tokens(text).first, first.leading else { return false }
        return broadcastNames.contains(first.word)
    }

    static func bestAlias(for word: String, names: Set<String>) -> String? {
        if names.contains(word) { return word }
        guard word.unicodeScalars.contains(where: han.contains) else { return nil }
        let prefix = word.prefix { $0.isASCII }
        if !prefix.isEmpty { return names.contains(String(prefix)) ? String(prefix) : nil }
        // Chinese aliases have no separator. Require a recognizable verb after the name.
        return names.filter { name in
            guard !name.isEmpty, word.hasPrefix(name) else { return false }
            let rest = word.dropFirst(name.count)
            return ["请","帮","来","做","整理","审","核对","检查","负责","总结","归纳","写","把","看"].contains { rest.hasPrefix($0) }
        }.max { $0.count < $1.count }
    }

    /// Replace only the known participant name, preserving adjacent verbs such as
    /// “＠beta审核@alpha”. Keep inline commands available to the write-action filter.
    static func reviewText(_ text: String, participants: [AgentConfig]) -> String {
        let aliases = Set(participants.flatMap {
            [$0.id, $0.handle, $0.name.replacingOccurrences(of: " ", with: "")]
        }.map { $0.lowercased() }.filter { !$0.isEmpty })
        let ns = text.lowercased() as NSString
        let output = NSMutableString(string: ns as String)
        for match in mention.matches(in: ns as String, range: NSRange(location: 0, length: ns.length)).reversed() {
            let word = ns.substring(with: match.range(at: 1))
            let alias = bestAlias(for: word, names: aliases) ?? word
            output.replaceCharacters(in: NSRange(location: match.range.location, length: 1 + alias.utf16.count), with: " @ ")
        }
        return output as String
    }

    static func planAssignee(in text: String, handles: Set<String>) -> String? {
        tokens(text).lazy.compactMap { bestAlias(for: $0.word, names: handles) }.first
    }

    struct Routing {
        var agents: [AgentConfig] = []
        var warning: String?
    }

    static func route(_ text: String, candidates: [AgentConfig], broadcast: [AgentConfig],
                      includeDisabled: Bool = false) -> Routing {
        let input = tokens(text)
        guard !input.isEmpty else { return Routing() }
        var aliases = [String: [AgentConfig]]()
        for a in candidates where a.isEnabled || includeDisabled {
            for name in Set([a.id.lowercased(), a.handle.lowercased(), a.name.lowercased().replacingOccurrences(of: " ", with: "")])
            where !name.isEmpty {
                aliases[name, default: []].append(a)
            }
        }
        let names = Set(aliases.keys)
        var targets = [AgentConfig]()
        var seen = Set<String>()
        for token in input {
            if broadcastNames.contains(token.word) {
                if !token.leading { continue }
                guard aliases[token.word] == nil else { return Routing(warning: "群发代号与成员重名，请先修改成员代号。") }
                return Routing(agents: broadcast)
            }
            guard let match = bestAlias(for: token.word, names: names), let options = aliases[match] else {
                if token.leading { return Routing(warning: "没有识别出开头的点名，请从候选中选择成员后再发送。") }
                continue
            }
            guard options.count == 1, let agent = options.first else {
                return Routing(warning: "@\(match) 对应多位成员，请使用唯一代号。")
            }
            if seen.insert(agent.id).inserted { targets.append(agent) }
        }
        return Routing(agents: targets)
    }
}
