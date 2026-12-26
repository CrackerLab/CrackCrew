import Foundation

/// Overnight Watchdog Engine & Implicit Review Intent Detector:
/// - Acquires macOS anti-sleep assertion while active so overnight runs don't suspend on display sleep.
/// - Fires periodically on a native timer, collects compact telemetry + file changes of the target AI,
///   asks the supervisor AI (e.g. GPT 6.2) in read-only mode to judge HEALTHY vs STUCK.
/// - If STUCK: creates a silent snapshot, hard-kills the stuck CLI process, and triggers a clean-session restart
///   with the supervisor's correction prompt (capped by maxRestarts circuit breaker).
@MainActor
final class WatchdogService {
    static let maximumIntervalMinutes = 365 * 24 * 60
    static func validInterval(_ minutes: Int) -> Int { min(max(1, minutes), maximumIntervalMinutes) }
    private var timers: [UUID: Timer] = [:]
    private var sleepAssertion: NSObjectProtocol?
    var hasSleepAssertion: Bool { sleepAssertion != nil }

    func syncSleepAssertion(anyActive: Bool) {
        if anyActive && !hasSleepAssertion {
            sleepAssertion = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled, .suddenTerminationDisabled, .userInitiated],
                reason: "GlassCrew 定时监工任务运行中"
            )
        } else if !anyActive, let assertion = sleepAssertion {
            ProcessInfo.processInfo.endActivity(assertion)
            sleepAssertion = nil
        }
    }

    func schedule(
        roomId: UUID,
        intervalMinutes: Int,
        onTick: @escaping @MainActor () -> Void
    ) {
        stop(roomId: roomId)
        let seconds = TimeInterval(Self.validInterval(intervalMinutes) * 60)
        let timer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: true) { _ in
            Task { @MainActor in
                onTick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        timers[roomId] = timer
        syncSleepAssertion(anyActive: !timers.isEmpty)
    }

    func stop(roomId: UUID) {
        timers[roomId]?.invalidate()
        timers.removeValue(forKey: roomId)
        syncSleepAssertion(anyActive: !timers.isEmpty)
    }

    func stopAll() {
        for (_, timer) in timers {
            timer.invalidate()
        }
        timers.removeAll()
        syncSleepAssertion(anyActive: false)
    }

    /// Parses supervisor verdict from structured lines.
    static func parseVerdict(_ text: String) -> (isStuck: Bool, summary: String, correction: String)? {
        var verdicts: [Bool] = []
        var summary = ""
        var correction = ""

        for rawLine in text.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            let upper = line.uppercased()
            if upper.hasPrefix("STATUS:") {
                switch upper.dropFirst(7).trimmingCharacters(in: .whitespaces) {
                case "STUCK": verdicts.append(true)
                case "HEALTHY": verdicts.append(false)
                default: return nil
                }
            } else if upper.hasPrefix("SUMMARY:") {
                summary = String(line.dropFirst(8)).trimmingCharacters(in: .whitespaces)
            } else if line.uppercased().hasPrefix("CORRECTION:") {
                correction = String(line.dropFirst(11)).trimmingCharacters(in: .whitespaces)
            }
        }

        guard verdicts.count == 1, let isStuck = verdicts.first else { return nil }
        if summary.isEmpty {
            summary = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if isStuck && correction.isEmpty {
            correction = "上一轮执行疑似陷入死循环或停滞，请换一种更直接的实现路径，先检查工作目录现有文件，再聚焦完成核心目标。"
        }
        return (isStuck, summary, correction)
    }

    /// Detects natural language watchdog requests like:
    /// "@neon 帮我做 XX；@gpt 每隔1小时检查 neon 有没有死循环"
    static func detectWatchdogProposal(
        in text: String,
        roomId: UUID,
        agents: [AgentConfig]
    ) -> PendingWatchdogProposal? {
        let lower = MessageSyntax.prose(text).lowercased()
        let watchdogKeywords = ["每隔", "每小时", "每1小时", "每 1 小时", "定时", "盯着", "监工", "巡检", "死循环", "检查当前状况", "卡死"]
        let matchedKeywordCount = watchdogKeywords.filter { lower.contains($0) }.count
        guard matchedKeywordCount >= 2 else { return nil }

        // Extract interval in minutes (supports "1小时", "2小时", "30分钟", "1分钟")
        var intervalMinutes = 60
        if let hourMatch = firstCapture(pattern: #"(\d+)\s*(?:个)?小时"#, in: text), let h = Int(hourMatch), h > 0 {
            intervalMinutes = min(h, maximumIntervalMinutes / 60) * 60
        } else if let minMatch = firstCapture(pattern: #"(\d+)\s*分钟"#, in: text), let m = Int(minMatch), m > 0 {
            intervalMinutes = min(m, maximumIntervalMinutes)
        }

        let mentionedInOrder = ControlProtocolParser.mentionedAgents(in: text, candidates: agents, broadcast: [])
        guard mentionedInOrder.count >= 2 else { return nil }
        // Convention: first @agent is the doer (e.g. @neon), second @agent is the supervisor (e.g. @gpt)
        let target = mentionedInOrder[0]
        let supervisor = mentionedInOrder[1]

        return PendingWatchdogProposal(
            roomId: roomId,
            targetAgentId: target.id,
            targetName: target.name,
            supervisorAgentId: supervisor.id,
            supervisorName: supervisor.name,
            intervalMinutes: intervalMinutes,
            maxRestarts: 3,
            goal: text
        )
    }

    /// Detects explicit review/audit requests in chat so the implicit Dynamic Island review pill
    /// activates ONLY while a supervisor is actively reviewing (e.g., "@gpt 审查 @neon", "@gpt 帮我检查代码", "review @neon").
    /// Returns `(supervisor, target)` when the prompt is clearly an audit/review request.
    static func detectExplicitReview(
        in text: String,
        mentionedAgents: [AgentConfig],
        allAgents: [AgentConfig],
        recentMessages: [ChatMessage]
    ) -> (supervisor: AgentConfig, target: AgentConfig?)? {
        let lower = text.lowercased()
        // Handles name the participants. A handle such as @checkpoint-author is not a review request.
        let request = MessageSyntax.reviewText(text, participants: mentionedAgents)
        let reviewKeywords = [
            "审核", "审查", "审阅", "复核", "审计", "帮我检查", "检查一下", "检查下",
            "评审", "挑刺", "找问题", "验收", "把关"
        ]
        let checksMember = request.range(of: #"检查\s*@"#, options: .regularExpression) != nil
        let englishReview = request.range(of: #"\b(?:review|audit|inspect|check)\b"#, options: .regularExpression) != nil
        guard englishReview || checksMember || reviewKeywords.contains(where: { request.contains($0) }) else { return nil }

        // Never hijack a multi-step collaboration / creation / editing workflow into a read-only single-turn review!
        guard mentionedAgents.count <= 2 else { return nil }
        let knownHandles = Set(allAgents.filter(\.isEnabled).map { $0.handle.lowercased() })
        if ControlProtocolParser.extractNaturalNumberedPlan(from: text, knownHandles: knownHandles).count >= 2 {
            return nil
        }
        let writeOrCreateKeywords = [
            "起草", "生成", "落盘", "写入", "修订", "修改", "改写", "合并", "补齐",
            "更新", "创建", "新建", "写一份", "做一份", "分两步", "分三步", "分步",
            "删除", "移除", "重命名", "移动", "替换", "重构", "切换分支"
        ]
        let englishActions = request.replacingOccurrences(
            of: #"\b(?:do not|don['’]t|never|without)\s+(?:write|edit|fix|create|update|delete|remove|move|rename|replace|refactor)\b"#,
            with: "", options: .regularExpression
        )
        let englishWrite = englishActions.range(
            of: #"\b(?:write|edit|fix|create|update|delete|remove|move|rename|replace|refactor)\b"#,
            options: .regularExpression
        ) != nil
        // A branch-switch command in a follow-up clause is a request to change the
        // workspace. Mentions of Git syntax inside a review can stay read-only.
        let branchSwitch = request.range(
            of: #"(?m)(?:^\s*|[，,。;；]\s*|\b(?:then|and)\s+|(?:然后|接着|随后|再|并)\s*)(?:请\s*)?(?:(?:执行|运行)\s*|(?:run|execute)\s+)?`?git[ \t]+(?:checkout|switch)\b(?![ \t]+(?:-h|--help)\b)"#,
            options: .regularExpression
        ) != nil
        // “审核 @甲 的修改 / 只复核，不要修改” refers to prior work or a prohibition.
        // A separate edit instruction in the same message still prevents read-only routing.
        let actions = request.replacingOccurrences(
            of: #"(?:@\s*的\s*|(?:不要|请勿|无需|禁止|不能|不得|不必|不需要|暂不|先不)\s*(?:直接|实际|再|你)?\s*)(?:修改|更新|修订|写入|落盘|合并|删除|改写|重构|生成|新建|创建|替换)"#,
            with: "", options: .regularExpression
        ).replacingOccurrences(
            // “刚生成的表格” and “给出修改意见” describe the material and the
            // review deliverable. A separate “并修改表格” still survives this pass.
            of: #"(?:刚刚|刚才|刚|已经|之前|此前)?(?:生成|新建|修改|更新|修订|改写|合并|写入|起草|创建)(?:过|好)?的|(?:修改|修订|改写)(?:建议|意见|痕迹|记录|历史)"#,
            with: "", options: .regularExpression
        )
        if englishWrite || branchSwitch || writeOrCreateKeywords.contains(where: { actions.contains($0) }) {
            return nil
        }

        // Need an explicit supervisor (first mentioned agent, e.g. @gpt in "@gpt 审查 @neon")
        guard let supervisor = mentionedAgents.first else { return nil }

        // Target is either the second mentioned agent (e.g. "@gpt 审查 @neon"),
        // an agent referenced by name/handle in the text, or the most recent other agent who spoke in the room.
        if mentionedAgents.count >= 2 {
            if request.range(of: #"@[^@]*(?:交给|交由|由|让|请|给)\s*@\s*(?:来|负责|帮忙|再|进行|做)?\s*(?:审核|审查|审阅|复核|检查|评审|把关|验收|review\b)"#,
                             options: .regularExpression) != nil {
                return (mentionedAgents[1], supervisor)
            }
            return (supervisor, mentionedAgents[1])
        }

        let otherMentionedByName = allAgents.first { agent in
            agent.isEnabled && agent.id != supervisor.id && (
                lower.contains(agent.handle.lowercased()) ||
                lower.contains(agent.name.lowercased())
            )
        }
        if let namedTarget = otherMentionedByName {
            return (supervisor, namedTarget)
        }

        if let lastOtherMsg = recentMessages.last(where: {
            $0.senderType == .agent && $0.agentId != nil && $0.agentId != supervisor.id &&
                $0.reviewReceipt == nil && !$0.isStreaming &&
                (!$0.isError || !$0.fileCards.isEmpty || $0.workspaceChanges?.isEmpty == false)
        }),
           let lastAgent = allAgents.first(where: { $0.id == lastOtherMsg.agentId }) {
            return (supervisor, lastAgent)
        }

        return (supervisor, nil)
    }

    private static func firstCapture(pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let nsText = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: nsText.length)),
              match.numberOfRanges > 1 else { return nil }
        return nsText.substring(with: match.range(at: 1))
    }
}
