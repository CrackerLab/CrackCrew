import Foundation

/// A suggestion from an assistant is display data only. The user chooses a recipient and
/// permissions separately. Neither the question nor any option is a command to the router.
public struct ReplyDecision: Codable, Equatable, Sendable {
    public let question: String
    public let options: [String]
    public let isStructured: Bool
    let originalTail: String?
    var dismissed: Bool?

    init?(question: String, options: [String], structured: Bool, originalTail: String? = nil) {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let options = options.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard (2...5).contains(options.count), Self.valid(question, limit: 180),
              options.allSatisfy({ Self.valid($0, limit: 120) }),
              Set(options.map { $0.lowercased() }).count == options.count else { return nil }
        self.question = question
        self.options = options
        self.isStructured = structured
        self.originalTail = originalTail.flatMap { $0.utf8.count <= 4_800 ? $0 : nil }
    }

    private static func valid(_ value: String, limit: Int) -> Bool {
        !value.isEmpty && value.utf8.count <= limit * 6 && value.count <= limit &&
            !value.contains("[[") && !value.contains("]]") &&
            !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0.value != 0x200D })
    }

    // History, search and plain text export retain a readable version, even in an older client.
    var summary: String { question + "\n" + options.map { "• \($0)" }.joined(separator: "\n") }

    static func structured(_ raw: String) -> Self? {
        guard raw.utf8.count <= 4800, raw.hasSuffix("]]"), raw.prefix(5).uppercased() == "[[ASK" else { return nil }
        let tail = raw.dropFirst(5).dropLast(2).drop(while: \.isWhitespace)
        guard tail.first == ":" || tail.first == "：" else { return nil }
        let parts = tail.dropFirst().split(omittingEmptySubsequences: false) { $0 == "|" || $0 == "｜" }.map(String.init)
        guard let question = parts.first else { return nil }
        return Self(question: question, options: Array(parts.dropFirst()), structured: true)
    }

    /// A narrow fallback for providers that don't emit ASK. Require a direct request in
    /// the final paragraph or a titled list. Ignore examples, code and quoted material.
    static func infer(from text: String) -> Self? {
        let tail = String(decoding: text.utf8.suffix(4608), as: UTF8.self)
        let cues = ["拍板", "选择", "确认", "是否允许", "是否同意", "是否继续", "授权", "决定", "哪一", "怎么做", "怎么处理",
                    "请问", "你想", "您想", "你更", "您更", "需要我", "要我", "由我", "来选", "选哪", "你希望", "您希望"]
        let hasReplyPrompt = tail.contains("请回复") || tail.contains("请直接回复")
            || tail.localizedCaseInsensitiveContains("which should i do next")
        guard hasReplyPrompt || cues.contains(where: tail.contains) else { return nil }
        let examples = ["例如", "示例", "举例", "样例", "比如", "格式如下", "模板", "原文", "引用", "假如", "他说", "她说", "对方说"]
        var markdown = MessageSyntax.Markdown()
        var rows: [(line: String, start: String.Index)] = []
        for raw in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let prose = markdown.prose(raw)
            if raw.allSatisfy(\.isWhitespace) { continue }
            guard let prose, raw.utf8.count <= 4800,
                  prose == raw || cues.contains(where: prose.contains) else {
                rows.removeAll(keepingCapacity: true)
                continue
            }
            let line = raw.replacingOccurrences(of: "**", with: "")
                .replacingOccurrences(of: "`", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            if rows.count == 7 { rows.removeFirst() }
            rows.append((line, raw.startIndex))
        }
        guard let last = rows.last else { return nil }
        func followsExample(_ index: Int) -> Bool {
            guard index > 0 else { return false }
            let prior = rows[index - 1].line
            let marker = prior.hasSuffix("：") || prior.hasSuffix(":")
            return marker && (examples.contains(where: prior.contains)
                || ["example:", "for example:", "template:", "quote:"].contains(prior.lowercased()))
        }
        func originalTail(from index: Int) -> String? {
            let source = text[rows[index].start...]
            let line = source.prefix(while: { !$0.isNewline })
            let trimmed = line.dropLast(line.reversed().prefix(while: { "。！!；; ".contains($0) }).count)
            let cut = trimmed.lastIndex(where: { "。！!；;".contains($0) }).map { text.index(after: $0) } ?? rows[index].start
            // Only remove a literal suffix represented by the active card. The transcript,
            // export, search and subsequent history still contain the complete message.
            let suffix = text[cut...]
            guard suffix.utf8.count <= 4_800 else { return nil }
            return suffix.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let end = CharacterSet(charactersIn: "。！？?!：: \t")
        func request(_ line: String) -> String? {
            let plain = line.drop(while: { $0 == "#" || $0.isWhitespace })
            let pieces = plain.split(whereSeparator: { "。！!；;".contains($0) })
            guard let sentence = pieces.last else { return nil }
            let str = sentence.trimmingCharacters(in: .whitespaces)
            guard !examples.contains(where: str.contains), !str.hasPrefix("「"), !str.hasPrefix("“"),
                  !str.hasPrefix("\""), !str.contains("[["), !str.hasSuffix("」"), !str.hasSuffix("”"),
                  !str.hasSuffix("\""), !str.contains("无需"), !str.contains("不需要") else { return nil }
            let value = str.trimmingCharacters(in: end)
            let direct = str.range(of: #"^(?:请(?:你|您|[ \t]*[A-Za-z0-9_\-]{1,40}[ \t]*)?(?:拍板|确认|选择|决定|授权)|(?:需要|等|由|还需|现在需要)(?:你|您)(?:来)?(?:拍板|决定|选择|确认)|(?:是否(?:允许|同意|授权)|能否授权)|(?:你|您)(?:来选|选哪|希望(?!的)))"#,
                                   options: .regularExpression) != nil
            if direct { return value }
            // Conversational forms must be actual questions. A suggestion or a description
            // of a preference must not stop a running workflow.
            guard str.last == "？" || str.last == "?" else { return nil }
            if value.contains("还是"), !value.contains("是否"), !value.contains("是不是"),
               value.range(of: #"^(?:请问(?:下(?:一步|轮))?(?:是|，|,|要|先|由|你|您)|[你您](?:更)?想(?!要的|的)|[你您]更倾向)"#,
                            options: .regularExpression) != nil {
                return value
            }
            return Self.listQuestion(value) || Self.proposedAction(value) ? value : nil
        }
        // An explicit reply prompt may follow the alternatives. Preserve the
        // preceding answer and use the actual option text for permission checks.
        if hasReplyPrompt, Self.asksForAB(last.line) {
            let index = rows.count - 1
            var start = index
            var choices = ["A", "B"]
            let bullets = #"^(?:[-*•]\s+|(?:[A-Ea-e1-5][.．、)）:：]|[（(][A-Ea-e1-5][）)])\s*)"#
            let preceding = rows.dropLast().reversed().prefix { row in
                row.line.range(of: bullets, options: .regularExpression) != nil
            }
            // A conditional invitation without defined alternatives should
            // stay in the answer and must not pause an unattended task.
            if last.line.hasPrefix("如果需要") && preceding.isEmpty { return nil }
            if !preceding.isEmpty {
                // Never hide another option, reorder a list or treat a number as A/B.
                guard preceding.count == 2 else { return nil }
                start -= 2
                for (offset, letter) in ["A","B"].enumerated() {
                    let line = rows[start + offset].line
                    let pattern = "^(?:\(letter)[.．、)）:：]|[（(]\(letter)[）)])\\s*"
                    guard let prefix = line.range(of: pattern, options: [.regularExpression,.caseInsensitive]) else { return nil }
                    choices[offset] = String(line[prefix.upperBound...])
                }
            }
            guard !followsExample(start) else { return nil }
            let suffix = text[rows[start].start...].trimmingCharacters(in: .whitespacesAndNewlines)
            return Self(question: last.line, options: choices, structured: false, originalTail: suffix)
        }
        if !followsExample(rows.count - 1), let value = request(last.line) {
            if let (title, choices) = Self.twoChoices(value) {
                return Self(question: title, options: choices, structured: false,
                            originalTail: originalTail(from: rows.count - 1))
            }
            // Ambiguous multi-way permission questions cannot be reduced to yes/no.
            guard !value.contains("还是") else { return nil }
            let asksPermission = ["是否允许", "是否同意", "是否授权", "能否授权", "请授权", "请你授权", "请您授权"]
            if asksPermission.contains(where: value.contains), value.count >= 6 {
                return Self(question: value + "？", options: ["同意本次请求", "暂不同意，保持现状"],
                            structured: false, originalTail: originalTail(from: rows.count - 1))
            }
            if Self.proposedAction(value) {
                return Self(question: value + "？", options: ["同意本次请求", "先不继续，保持现状"],
                            structured: false, originalTail: originalTail(from: rows.count - 1))
            }
        }
        var options: [String] = []
        for index in rows.indices.reversed() {
            let row = rows[index].line
            if let range = row.range(of: #"^(?:[-*•]\s+|(?:[A-Ea-e1-5][.．、)）:：]|[（(][A-Ea-e1-5][）)])\s*)"#, options: .regularExpression) {
                options.append(String(row[range.upperBound...]))
                continue
            }
            guard !followsExample(index), let question = request(row) else { break }
            return Self(question: question, options: options.reversed(), structured: false, originalTail: originalTail(from: index))
        }
        return nil
    }

    /// Keep labels visible in the card and reply without changing the underlying
    /// text used to check whether a choice grants or declines write permission.
    public func optionLabel(at index: Int) -> String {
        guard options.indices.contains(index) else { return "" }
        let value = options[index]
        guard !isStructured, options.count == 2, options != ["A", "B"],
              Self.asksForAB(question) else { return value }
        return (index == 0 ? "A. " : "B. ") + value
    }

    private static func asksForAB(_ value: String) -> Bool {
        guard value.utf8.count <= 180 else { return false }
        let prompt = #"^(?:(?:如果需要[，,]\s*)?请(?:直接)?回复[：:\s]*A\s*(?:或(?:者)?|/)\s*B(?:\s*即可)?[。.!！?？]?|Which should I do next[,，:：]\s*A\s+or\s+B[?？])$"#
        return value.range(of: prompt, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// These headings are meaningful only when followed by an actual list of choices.
    private static func listQuestion(_ value: String) -> Bool {
        ["怎么做更合适", "下一步怎么做", "下一步怎么处理", "你更倾向哪一种", "您更倾向哪一种",
         "你更倾向哪个方案", "您更倾向哪个方案"].contains(value)
    }

    /// Do not turn arbitrary yes/no questions (e.g. a factual check) into permission cards.
    private static func proposedAction(_ value: String) -> Bool {
        value.range(of: #"^(?:是否(?:由我)?继续(?:下一轮|下一步|排版|整理|合并)|(?:是否需要我|需要我|要我|要不要我)(?:现在|直接|继续|来)?(?:排版|整理|合并|生成副本|写入任务目录|修改文件)(?:吗)?)$"#,
                    options: .regularExpression) != nil
    }

    private static func twoChoices(_ value: String) -> (String, [String])? {
        let parts = value.split(maxSplits: 1, omittingEmptySubsequences: false,
                                whereSeparator: { $0 == ":" || $0 == "：" })
        let label = parts.count == 2 ? String(parts[0]) : ""
        let title = label.count > 6 && !label.hasSuffix("拍板") ? label : "下一步怎么处理？"
        let trim = CharacterSet(charactersIn: "，,？?。 \t")
        let subject = String(parts.last ?? "").trimmingCharacters(in: trim)
        let pair = subject.components(separatedBy: "还是")
        if pair.count == 2 {
            let first = pair[0].replacingOccurrences(
                of: #"^(?:请(?:你|您)?(?:选择|确认)|请问(?:下(?:一步|轮))?(?:是|，|,)?(?:[你您]想)?|[你您](?:更)?(?:希望|想|倾向))"#,
                with: "", options: .regularExpression)
            return (title, [first, pair[1]].map { $0.trimmingCharacters(in: trim) })
        }

        // Require an explicit decision header. Don't split paths, dates, ratios or URLs.
        guard !label.isEmpty, ["决定", "拍板", "选择"].contains(where: label.contains) else { return nil }
        let divided = subject.components(separatedBy: " / ")
        if divided.count == 2, !subject.contains("://"), !divided.contains(where: { $0.contains("/") }) {
            return (title, divided.map { $0.trimmingCharacters(in: trim) })
        }
        // Only accept a complete A/B pair, never silently drop a C or a trailing note.
        let fields = subject.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "，" || $0 == "," })
        guard fields.count == 2,
              subject.range(of: #"(?:^|[\s，,、])C[：:．.、)）\s]"#, options: .regularExpression) == nil else { return nil }
        var choices: [String] = []
        for (index, item) in fields.enumerated() {
            let text = item.trimmingCharacters(in: trim)
            let prefix = index == 0 ? "A" : "B"
            guard text.hasPrefix(prefix), let divider = text.dropFirst().first,
                  ".．、:：)） \t".contains(divider) else { return nil }
            choices.append(String(text.dropFirst(2)).trimmingCharacters(in: trim))
        }
        return (title, choices)
    }

}

extension ChatMessage {
    /// Avoid repeating a card's text above it. The persisted answer stays complete.
    public var answerBody: String {
        guard let decision else { return content }
        if !decision.isStructured {
            guard let tail = decision.originalTail, !tail.isEmpty, content.hasSuffix(tail) else { return content }
            return content.dropLast(tail.count).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let summary = decision.summary
        if content == summary { return "" }
        guard content.hasSuffix("\n\n" + summary) else { return content }
        return String(content.dropLast(2 + summary.count))
    }
}

extension ChatMessage {
    /// Keep incomplete control lines out of live text. The final parser is authoritative.
    public var displayDraft: Self {
        guard isStreaming, !content.isEmpty else { return self }
        guard content.utf8.suffix(5_000).contains(0x5B) else { return self }
        var remaining = content
        for _ in 0..<4 {
            guard let end = remaining.lastIndex(where: { !$0.isWhitespace }) else { break }
            let after = remaining.index(after: end)
            let start = remaining[..<after].lastIndex(where: \.isNewline).map { remaining.index(after: $0) } ?? remaining.startIndex
            let row = remaining[start..<after].drop(while: { $0 == " " })
            let head = row.prefix(10).uppercased()
            guard ["[[ASK:", "[[ASK：", "[[NEXT:", "[[NEXT：", "[[TODO-DONE:"].contains(where: {
                head.hasPrefix($0) || $0.hasPrefix(head)
            }), !head.isEmpty else { break }
            remaining = String(remaining[..<start])
        }
        guard remaining != content else { return self }
        var display = self
        display.content = remaining.trimmingCharacters(in: .newlines)
        return display
    }
}

extension ReplyDecision {
    /// Prevent a contradictory “allow writing” reply under a read-only turn. Matching
    /// this label can only require confirmation. It can never grant a capability.
    public func requiresWriteConsent(for choice: Int?) -> Bool {
        guard let choice, options.indices.contains(choice) else { return false }
        let option = options[choice]
        if declinesWrite(for: choice) { return false }
        let positive = ["是", "是的", "同意", "允许", "可以", "确认", "批准", "同意本次请求", "同意写入", "允许写入"].contains(option)
        let text = positive ? question + option : option
        return ["写入", "写权限", "落盘", "保存到", "覆盖文件", "修改文件"].contains(where: text.contains) &&
            (positive || ["同意", "放开", "开放", "开启", "授予", "允许", "授权", "批准", "由我写入", "直接写入"].contains(where: option.contains))
    }

    /// A refusal or explicitly read-only choice must never travel with a write grant.
    public func declinesWrite(for choice: Int?) -> Bool {
        guard let choice, options.indices.contains(choice) else { return false }
        let option = options[choice]
        if ["否", "不用", "暂缓", "不同意", "拒绝"].contains(option) { return true }
        if ["暂不同意", "不允许", "不授权", "只读", "不写", "保持现状", "不要写", "无需写", "不落盘",
            "暂不写", "不修改文件", "拒绝写入", "不同意写入", "别写入", "不授予", "不要修改文件"]
            .contains(where: option.contains) { return true }
        guard ["写入", "写权限", "落盘", "覆盖文件", "修改文件", "保存到"].contains(where: option.contains)
        else { return false }
        let declined = ["不直接", "不批准", "不开放", "不开启", "不放开", "不要", "不同意", "不予", "暂缓",
                        "拒绝", "禁止", "不得", "先别", "不必", "暂不", "无需"]
        return declined.contains(where: option.contains)
    }
}
