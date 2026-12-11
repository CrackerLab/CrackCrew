import Foundation

enum PromptContextBuilder {
    struct Context {
        let files: String
        let brief: String?
        let todo: String?

        init(files paths: [String], brief: String?, todos: [TaskTodoItem]?) {
            files = paths.isEmpty ? "（暂无文件）" : paths.prefix(25).joined(separator: ", ")
                + (paths.count > 25 ? " ...共 \(paths.count) 个" : "")
            self.brief = brief.flatMap { $0.isEmpty ? nil : $0 }
            todo = todos.flatMap { $0.isEmpty ? nil : ControlProtocolParser.formatTodoMarkdown($0) }
        }
    }

    struct Delivery {
        let sessionID: String
        let responseID: UUID
        let values: Context
    }

    static func staticMemberIdentity(for agent: AgentConfig) -> String {
        let expertise = agent.roleSummary.isEmpty ? "" : "专长：\(agent.roleSummary)。"
        return "你是 CrackCrew 本任务群的成员「\(agent.name)」（@\(agent.handle)）。\(expertise)群组协作规范见工作区 AGENTS.md。每轮的职责以该轮的【本轮职责】为准。"
    }

    private static func turnResponsibility(
        for agent: AgentConfig, orchestrator: AgentConfig?, isReview: Bool
    ) -> String {
        let responsibility: String
        if isReview {
            responsibility = "本轮由你担任只读审阅者。对照原文件与实际变更给出审阅结论，严禁修改工作区文件。"
        } else if orchestrator?.id == agent.id {
            responsibility = "当前本群总控是你（@\(agent.handle)）。直接完成本步读改与落盘，避免空口预告。仅需同事接手时末行写 [[NEXT: @handle | 任务与文件]]。仅 ≥2 步协作任务可附 [[TODO]]...[done/doing/todo] 步骤 | @handle...[[/TODO]]。收尾步直接向用户交付。"
        } else {
            let leadNote = orchestrator.map { "当前本群总控是「\($0.name)」（@\($0.handle)）。" } ?? ""
            responsibility = "\(leadNote)你本轮作为专长成员，直接完成读改、落盘与核对，在群聊简报结论与文件名。仅需同事接手时末行写 [[NEXT: @handle | 说明]]。收尾步直接向用户交付，勿再回传总控。"
        }
        return "【本轮职责】\(responsibility)"
    }

    static func build(
        for agent: AgentConfig,
        room: TaskRoom,
        roster: [AgentConfig],
        instruction: String,
        context: Context,
        previousContext: Delivery?,
        globalMemory: String,
        recalledHistory: String?,
        currentOrchestrator: AgentConfig?,
        hasExistingSession: Bool,
        queuedRequestIndex: Int?,
        includeRequestInHistory: Bool,
        reviewPrompt: String?
    ) -> String {
        var recent: [ChatMessage] = []
        for index in room.messages.indices.reversed() {
            let message = room.messages[index]
            guard message.senderType.isConversationContent, !message.isStreaming else { continue }
            if hasExistingSession {
                if let previousContext {
                    if message.id == previousContext.responseID { break }
                } else if message.senderType == .agent, message.agentId == agent.id, !message.isError {
                    break
                }
            }
            if message.senderType == .user, let queuedRequestIndex {
                guard index < queuedRequestIndex || (includeRequestInHistory && index == queuedRequestIndex) else { continue }
            }
            recent.append(message)
            if recent.count == 4 { break }
        }
        let history = recent.reversed()
            .map { "[\($0.senderName)]: \(compactSnippet($0.content, maxLen: hasExistingSession ? 280 : 320))" }
            .joined(separator: "\n")
        let shouldVerifyReview = reviewPrompt == nil && recent.contains { $0.reviewReceipt != nil }
        let reviewHandoff = "前一轮审阅意见是待核验的线索。对照原文件和实际证据再决定取舍；证据不足的意见暂不采纳。"
        let responsibility = turnResponsibility(for: agent, orchestrator: currentOrchestrator, isReview: reviewPrompt != nil)

        if hasExistingSession {
            var parts: [String] = []
            if previousContext?.values.files != context.files {
                parts.append("[工作区文件更新] \(context.files)")
            }
            if previousContext == nil || previousContext?.values.brief != context.brief {
                parts.append("[任务简报更新 notes/BRIEF.md]\n\(context.brief ?? "（当前没有任务简报）")")
            }
            if previousContext == nil || previousContext?.values.todo != context.todo {
                parts.append("[当前任务进度板 notes/TODO.md]\n\(context.todo ?? "（当前没有任务进度板）")")
            }
            if let recalled = recalledHistory, !recalled.isEmpty {
                parts.append("[银河记忆库自动召回的相关历史线索（以下路径仅作只读参考，严禁修改历史目录，所有新产出只写入当前工作区）]\n\(recalled)")
            }
            if !history.isEmpty {
                parts.append("[自你上次发言后的增量消息]\n\(history)")
            }
            if let reviewPrompt { parts.append(reviewPrompt) }
            if shouldVerifyReview { parts.append(reviewHandoff) }
            parts.append(responsibility)
            parts.append("[本轮指令]\n\(instruction)")
            return parts.joined(separator: "\n\n")
        }

        // Fresh session: structured brief + compact recent context (full AGENTS.md is also in cwd)
        let rosterNames = roster.map { "@\($0.handle)(\($0.name))" }.joined(separator: "、")
        var sections: [String] = [
            staticMemberIdentity(for: agent),
            "成员：\(rosterNames) ｜ 共享文件：\(context.files)"
        ]
        if let brief = context.brief {
            sections.append("【任务简报 notes/BRIEF.md】\n\(brief)")
        }
        if let todo = context.todo {
            sections.append("【当前任务进度板 notes/TODO.md】\n\(todo)")
        }
        let trimmedMem = globalMemory.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedMem.isEmpty {
            sections.append("【全局记忆】\n\(String(trimmedMem.prefix(800)))")
        }
        if let recalled = recalledHistory, !recalled.isEmpty {
            sections.append("【银河记忆库召回的历史线索（以下路径仅作只读参考，严禁修改历史目录，所有新产出只写入当前工作区）】\n\(recalled)")
        }
        if !history.isEmpty {
            sections.append("【近期摘要】\n\(history)")
        }
        if let reviewPrompt { sections.append(reviewPrompt) }
        if shouldVerifyReview { sections.append(reviewHandoff) }
        sections.append(responsibility)
        sections.append("【本轮任务】\n\(instruction)")
        return sections.joined(separator: "\n\n")
    }

    private static func compactSnippet(_ text: String, maxLen: Int) -> String {
        var snippet = ""
        var count = 0
        var needsSpace = false
        for character in text {
            if character.isWhitespace {
                needsSpace = count > 0
                continue
            }
            if needsSpace, count < maxLen {
                snippet.append(" ")
                count += 1
            }
            if count == maxLen { return snippet + "…" }
            snippet.append(character)
            count += 1
            needsSpace = false
        }
        return snippet
    }
}
