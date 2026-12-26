import Foundation

enum ControlProtocolParser {
    static func mentionedAgents(in text: String, candidates: [AgentConfig], broadcast: [AgentConfig],
                                includeDisabled: Bool = false) -> [AgentConfig] {
        MessageSyntax.route(text, candidates: candidates, broadcast: broadcast, includeDisabled: includeDisabled).agents
    }

    static func findAgent(byHandle raw: String, in candidates: [AgentConfig], includeDisabled: Bool = false) -> AgentConfig? {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "@", with: "")
            .lowercased()
        return candidates.first(where: {
            (includeDisabled || $0.isEnabled) && (
                $0.handle.lowercased() == clean ||
                $0.id.lowercased() == clean ||
                $0.name.lowercased().replacingOccurrences(of: " ", with: "") == clean
            )
        })
    }

    static func parseTodoBlock(from text: String) -> (String, [TaskTodoItem]?) {
        guard text.localizedCaseInsensitiveContains("[[TODO]]") else { return (text, nil) }
        var markdown = MessageSyntax.Markdown()
        var opening: String.Index?
        var rows: [String] = []
        var block: Range<String.Index>?
        var items: [TaskTodoItem]?
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            guard let prose = markdown.prose(line), prose == line else {
                opening = nil
                if !line.trimmingCharacters(in: .whitespaces).isEmpty { block = nil }
                continue
            }
            let value = prose.trimmingCharacters(in: .whitespaces)
            if value.isEmpty { continue }
            if value.uppercased() == "[[TODO]]" {
                opening = line.startIndex
                block = nil
                rows = []
            } else if let start = opening, value.uppercased() == "[[/TODO]]" {
                let parsed = parseTodoLines(from: rows.joined(separator: "\n"))
                if !parsed.isEmpty, parsed.count == rows.count {
                    block = start..<line.endIndex
                    items = parsed
                }
                opening = nil
            } else if opening != nil {
                rows.append(prose)
            } else if block != nil, matchRelayDirective(in: value) == nil, ReplyDecision.structured(value) == nil,
                      value.range(of: #"^\[\[TODO-DONE\s*[:：]\s*[0-9A-Fa-f-]{36}\]\]$"#, options: .regularExpression) == nil {
                block = nil
            }
        }
        guard let block, let items else { return (text, nil) }
        var body = text
        body.removeSubrange(block)
        return (body, items)
    }

    struct TrailingControls: Sendable {
        let cleanedText: String
        let relayDirective: RelayDirective?
        let explicitlyCompleted: Bool
        let decision: ReplyDecision?
    }

    static func parseRelayDirective(from text: String) -> (String, RelayDirective?) {
        guard let control = trailingControlLine(in: text),
              let directive = matchRelayDirective(in: control.text) else {
            return (text, nil)
        }
        return (String(text[..<control.start]), directive)
    }

    /// Peels trailing `[[NEXT: ...]]` and `[[TODO-DONE: <uuid>]]` control directives in any order
    /// (separate lines, separated by blank lines, or adjacent on the final control line),
    /// while refusing quoted or fenced Markdown examples via `trailingControlLine`.
    static func parseTrailingControls(from text: String, todoItemID: UUID?) -> TrailingControls {
        var remaining = text
        var relayDirective: RelayDirective?
        var explicitlyCompleted = false
        var decision: ReplyDecision?

        while let control = trailingControlLine(in: remaining) {
            let lineText = control.text
            if decision == nil, let question = ReplyDecision.structured(lineText) {
                decision = question
                remaining = String(remaining[..<control.start])
                continue
            }
            if let todoItemID, !explicitlyCompleted, matchesTodoCompletion(lineText, expectedID: todoItemID) {
                explicitlyCompleted = true
                remaining = String(remaining[..<control.start])
                continue
            }
            if relayDirective == nil, let directive = matchRelayDirective(in: lineText) {
                relayDirective = directive
                remaining = String(remaining[..<control.start])
                continue
            }
            if let todoItemID, !explicitlyCompleted, relayDirective == nil,
               let combined = matchCombinedTrailingControls(in: lineText, expectedID: todoItemID) {
                relayDirective = combined
                explicitlyCompleted = true
                remaining = String(remaining[..<control.start])
                continue
            }
            break
        }

        // A question takes precedence over conflicting automatic actions in either order.
        let pending = decision ?? ReplyDecision.infer(from: remaining)
        var clean = remaining.trimmingCharacters(in: .whitespacesAndNewlines)
        if let decision {
            clean += (clean.isEmpty ? "" : "\n\n") + decision.summary
        }
        return TrailingControls(
            cleanedText: clean,
            relayDirective: pending == nil ? relayDirective : nil,
            explicitlyCompleted: pending == nil && explicitlyCompleted,
            decision: pending
        )
    }

    private static func matchRelayDirective(in line: String) -> RelayDirective? {
        let pattern = #"^\[\[NEXT\s*[:：]\s*@?([A-Za-z0-9_\-\u4e00-\u9fa5]+)\s*[|｜]\s*((?:(?!\]\]).)+)\]\]$"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let nsLine = line as NSString
        guard let marker = regex.firstMatch(in: line, range: NSRange(location: 0, length: nsLine.length)) else {
            return nil
        }
        let handle = nsLine.substring(with: marker.range(at: 1))
        let instruction = nsLine.substring(with: marker.range(at: 2)).trimmingCharacters(in: .whitespaces)
        guard !instruction.isEmpty else { return nil }
        return RelayDirective(targetHandle: handle, instruction: instruction)
    }

    private static func matchesTodoCompletion(_ line: String, expectedID: UUID) -> Bool {
        let pattern = #"^\[\[TODO-DONE\s*[:：]\s*([0-9A-Fa-f-]+)\]\]$"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return false }
        let nsLine = line as NSString
        guard let match = regex.firstMatch(in: line, range: NSRange(location: 0, length: nsLine.length)) else {
            return false
        }
        return UUID(uuidString: nsLine.substring(with: match.range(at: 1))) == expectedID
    }

    private static func matchCombinedTrailingControls(in line: String, expectedID: UUID) -> RelayDirective? {
        let tokenPattern = #"\[\[(?:NEXT\s*[:：]\s*@?[A-Za-z0-9_\-\u4e00-\u9fa5]+\s*[|｜]\s*(?:(?!\]\]).)+|TODO-DONE\s*[:：]\s*[0-9A-Fa-f-]+)\]\]"#
        guard let regex = try? NSRegularExpression(pattern: tokenPattern, options: [.caseInsensitive]) else { return nil }
        let nsLine = line as NSString
        let matches = regex.matches(in: line, range: NSRange(location: 0, length: nsLine.length))
        guard matches.count == 2 else { return nil }

        // Ensure nothing besides whitespace separates the two directives on this line.
        var cursor = 0
        for match in matches {
            let gap = nsLine.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            guard gap.allSatisfy(\.isWhitespace) else { return nil }
            cursor = match.range.location + match.range.length
        }
        let tail = nsLine.substring(from: cursor)
        guard tail.allSatisfy(\.isWhitespace) else { return nil }

        let first = nsLine.substring(with: matches[0].range)
        let second = nsLine.substring(with: matches[1].range)
        if matchesTodoCompletion(first, expectedID: expectedID), let directive = matchRelayDirective(in: second) {
            return directive
        }
        if let directive = matchRelayDirective(in: first), matchesTodoCompletion(second, expectedID: expectedID) {
            return directive
        }
        return nil
    }

    static func trailingControlLine(in text: String) -> (text: String, start: String.Index)? {
        guard let finalCharacter = text.lastIndex(where: { !$0.isWhitespace }) else { return nil }
        let end = text.index(after: finalCharacter)
        let start = text[..<end].lastIndex(where: \.isNewline).map { text.index(after: $0) } ?? text.startIndex
        let line = text[start..<end]
        let indent = line.prefix(while: { $0 == " " || $0 == "\t" })
        guard indent.count < 4, !indent.contains("\t"), line.dropFirst(indent.count).hasPrefix("[[") else { return nil }

        var markdown = MessageSyntax.Markdown()
        for row in text[..<start].split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).dropLast() {
            _ = markdown.prose(row)
        }
        guard let prose = markdown.prose(line), prose.dropFirst(indent.count).hasPrefix("[[") else { return nil }
        return (String(line.dropFirst(indent.count)), start)
    }

    // MARK: - Workspace Todo lists

    static func formatTodoMarkdown(_ items: [TaskTodoItem]) -> String {
        var lines: [String] = ["# 任务进度清单 (CrackCrew)", ""]
        for item in items {
            let box: String
            switch item.status {
            case .done: box = "[x]"
            case .inProgress: box = "[-]"
            case .pending: box = "[ ]"
            }
            if let handle = item.assigneeHandle, !handle.isEmpty {
                lines.append("- \(box) \(item.title) | @\(handle)")
            } else {
                lines.append("- \(box) \(item.title)")
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Tolerant parser for both `[[TODO]]` blocks and standard Markdown `- [x] / [-] / [ ]` checklists.
    static func parseTodoLines(from block: String) -> [TaskTodoItem] {
        var items: [TaskTodoItem] = []
        let pattern = #"^(?:[-*•]\s*|\d+\.\s*)?\[([^\]]*)\]\s*(.+)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return [] }

        for rawLine in block.split(whereSeparator: \.isNewline) {
            let line = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let nsLine = line as NSString
            guard let m = regex.firstMatch(in: line, range: NSRange(location: 0, length: nsLine.length)) else { continue }

            let token = nsLine.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let rest = nsLine.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rest.isEmpty else { continue }

            let status: TodoItemStatus
            if token == "x" || token == "done" || token == "✓" || token == "✔" || token == "完成" || token == "已完成" {
                status = .done
            } else if token == "-" || token == "doing" || token == "in_progress" || token == "in-progress" || token == "active" || token == "进行中" {
                status = .inProgress
            } else {
                status = .pending
            }

            var titlePart = rest
            var assignee: String? = nil

            // Split optional trailing `| @handle` (supports half-width | and full-width ｜)
            let splitParts = rest.components(separatedBy: CharacterSet(charactersIn: "|｜"))
            if splitParts.count >= 2 {
                let lastSeg = splitParts.last!.trimmingCharacters(in: .whitespacesAndNewlines)
                if let atIdx = lastSeg.firstIndex(of: "@") {
                    let afterAt = String(lastSeg[lastSeg.index(after: atIdx)...])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .components(separatedBy: .whitespaces)
                        .first ?? ""
                    let cleanHandle = afterAt.trimmingCharacters(in: CharacterSet(charactersIn: "()（）,，.。"))
                    if !cleanHandle.isEmpty {
                        assignee = cleanHandle.lowercased()
                        titlePart = splitParts.dropLast().joined(separator: " | ").trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
            }

            guard !titlePart.isEmpty else { continue }
            items.append(TaskTodoItem(title: titlePart, status: status, assigneeHandle: assignee))
        }
        return items
    }

    /// Fallback extractor for natural-language numbered multi-step plans from an Orchestrator
    /// (e.g. "1. **@dsfree 起草**：...", "2. **@mimo 审阅补漏**：...", "3. **我（@hy4）终稿**：...")
    /// so lightweight/free models still reliably populate the floating Todo board without memorizing syntax!
    static func extractNaturalNumberedPlan(from text: String, knownHandles: Set<String>) -> [TaskTodoItem] {
        guard !knownHandles.isEmpty else { return [] }
        let linePattern = #"^\s*(?:\*{0,2})?(?:第?[1-9][0-9]?[步、\.．\):：]|\([1-9]\))\s*(.+)$"#
        guard let lineRegex = try? NSRegularExpression(pattern: linePattern) else { return [] }

        var candidates: [TaskTodoItem] = []
        var assignedCount = 0

        var markdown = MessageSyntax.Markdown()
        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            guard let prose = markdown.prose(rawLine) else { continue }
            // Mask literals for control recognition but keep filenames and snippets in titles.
            let clean = prose.trimmingCharacters(in: .whitespacesAndNewlines)
            guard lineRegex.firstMatch(in: clean, range: NSRange(clean.startIndex..., in: clean)) != nil else { continue }
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let nsLine = line as NSString
            guard let m = lineRegex.firstMatch(in: line, range: NSRange(location: 0, length: nsLine.length)) else { continue }
            var body = nsLine.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { continue }

            // Extract first known @handle mentioned on this numbered step
            let matchedHandle = MessageSyntax.planAssignee(in: body, handles: knownHandles)
            if matchedHandle != nil { assignedCount += 1 }

            // Strip markdown bold markers & tidy into a crisp 1-line step title
            body = body.replacingOccurrences(of: "**", with: "")
                .replacingOccurrences(of: "__", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)

            // Shorten overly long explanations after "：" or ":" to keep the floating card crisp
            if body.count > 34 {
                if let sepRange = body.range(of: "：") ?? body.range(of: ":") {
                    let head = String(body[..<sepRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                    let tail = String(body[sepRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                    let compactTail = String(tail.prefix(24))
                    body = head.count >= 4 ? "\(head)：\(compactTail)\(tail.count > 24 ? "…" : "")" : String(body.prefix(34)) + "…"
                } else {
                    body = String(body.prefix(34)) + "…"
                }
            }

            candidates.append(TaskTodoItem(
                title: body,
                status: candidates.isEmpty ? .inProgress : .pending,
                assigneeHandle: matchedHandle
            ))
        }

        // Require >= 2 numbered steps AND at least 2 explicit teammate @handle assignments
        // so normal numbered answers/lists never falsely trigger the Todo board!
        guard candidates.count >= 2 && assignedCount >= 2 else { return [] }
        return Array(candidates.prefix(8))
    }
}
