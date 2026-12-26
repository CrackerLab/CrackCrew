import Foundation

// MARK: - Unified NDJSON Stream Parser (Verified for agy 1.5.30, codex 0.174.0, opencode 1.19.6)

final class StreamEventParser {
    let driver: DriverType
    private let lock = NSLock()
    private var accumulatedText = ""
    private var agyResponseStep: Int?
    private var lastFullMessage = ""
    /// UTF-16 length of `lastFullMessage`. Snapshot streams (OpenCode/Codex) resend the full text on every
    /// event; JSONSerialization hands us bridged NSStrings, so Character-level `hasPrefix`/`count` on them is
    /// O(n) with a large constant and turns a long reply into O(n^2). Literal UTF-16 comparison is a memcmp.
    private var lastFullMessageUTF16Count = 0
    private var seenActivityKeys: Set<String> = []
    private var seenReasoningPartLengths: [String: Int] = [:]
    private var _capturedSessionId: String?
    private var _capturedError: String?
    private var sawCodexReconnect = false
    private var _capturedToolError: String?
    private var _capturedModel: String?
    private var _capturedUsage: TokenUsageSnapshot?
    private var _agyAccumulatedUsage = TokenUsageSnapshot()
    private var _openCodeAccumulatedUsage = TokenUsageSnapshot()
    private let customJSONEvents: Bool
    private var customLineSeen = false
    private var plainStream = PlainTextStream()
    private var partOrder: [String] = []
    private var parts: [String: String] = [:]
    private var _openCodeCurrentStepText: String {
        partOrder.compactMap { parts[$0] }.joined(separator: "\n\n")
    }

    private func resetOpenCodeStep() {
        parts.removeAll(keepingCapacity: true)
        partOrder.removeAll(keepingCapacity: true)
        setLastFullMessage("", length: 0)
    }
    private var _openCodeFinalStopText = ""
    private var _confirmedCompletion = false

    var confirmedCompletion: Bool { lock.withLock { _confirmedCompletion } }
    var endedDuringReconnect: Bool {
        lock.withLock { sawCodexReconnect && !_confirmedCompletion && _capturedError == nil }
    }

    var capturedSessionId: String? {
        lock.lock()
        defer { lock.unlock() }
        return _capturedSessionId
    }

    var capturedError: String? {
        lock.lock()
        defer { lock.unlock() }
        return _capturedError
    }

    var capturedToolError: String? {
        lock.lock()
        defer { lock.unlock() }
        return _capturedToolError
    }

    var capturedModel: String? {
        lock.lock()
        defer { lock.unlock() }
        return _capturedModel
    }

    var capturedUsage: TokenUsageSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        if let u = _capturedUsage, u.hasData {
            return u
        }
        if driver == .agyCLI && _agyAccumulatedUsage.hasData {
            return _agyAccumulatedUsage
        }
        return _openCodeAccumulatedUsage.hasData ? _openCodeAccumulatedUsage : nil
    }

    private var progressSnapshots: [String: ToolActivity] = [:]
    private var snapshotOrder: [String] = []
    private var trailingSpaces: Set<String> = []
    private var finishedCodexIDs: [String] = []
    private var _receivedThinkingSignal = false
    var receivedThinkingSignal: Bool { lock.withLock { _receivedThinkingSignal } }
    private var codexLastAnswerID: String?
    private var codexDraftMayBeProgress = false

    /// Only strings explicitly addressed to the user enter this lane. Do not use tool inputs,
    /// command output, internal thoughts, provider IDs or reasoning payloads as bubble text.
    private func publicStep(_ value: String, key: String? = nil, clearsDraft: Bool = false) -> ReplyProgressEvent? {
        let label = ToolActivity.shortLabel(value)
        guard !label.isEmpty else { return clearsDraft ? .replaceDraft("") : nil }
        var step = ToolActivity(label: label, isProgressSummary: true)
        if let key, !key.isEmpty {
            if let old = progressSnapshots[key] {
                if !clearsDraft && label == old.label { return nil }
                step.id = old.id
                step.timestamp = old.timestamp
            } else {
                snapshotOrder.append(key)
                if snapshotOrder.count > ToolActivity.historyLimit {
                    let first = snapshotOrder.removeFirst()
                    progressSnapshots[first] = nil
                    trailingSpaces.remove(first)
                }
            }
            progressSnapshots[key] = step
        }
        return .step(step, clearsDraft: clearsDraft)
    }

    private func publicDelta(_ delta: String, key: String) -> ReplyProgressEvent? {
        let previous = progressSnapshots[key]?.label ?? ""
        guard !delta.isEmpty, previous.count < ToolActivity.labelLimit else { return nil }
        let separator = trailingSpaces.remove(key) != nil ? " " : ""
        let progress = publicStep(previous + separator + delta, key: key)
        if progressSnapshots[key] != nil && delta.last?.isWhitespace == true {
            trailingSpaces.insert(key)
        }
        return progress
    }

    private func thinkingSignal(_ text: String?, snapshotID: String? = nil) -> ReplyProgressEvent? {
        guard let text, !text.isEmpty else { return nil }
        if let snapshotID, !snapshotID.isEmpty {
            let length = text.utf16.count
            guard length > seenReasoningPartLengths[snapshotID, default: 0] else { return nil }
            seenReasoningPartLengths[snapshotID] = length
        }
        _receivedThinkingSignal = true
        return .thinking
    }

    private func moveDraftToProgress() -> ReplyProgressEvent? {
        guard !accumulatedText.isEmpty else { return nil }
        let text = accumulatedText
        accumulatedText = ""
        setLastFullMessage("", length: 0)
        if let id = codexLastAnswerID, !id.isEmpty {
            finishedCodexIDs.append(id)
            if finishedCodexIDs.count > ToolActivity.historyLimit { finishedCodexIDs.removeFirst() }
        }
        codexLastAnswerID = nil
        codexDraftMayBeProgress = false
        return publicStep(text, clearsDraft: true)
    }

    private func toolLabel(_ name: String) -> String {
        let lower = name.lowercased()
        if lower.contains("read") || lower.contains("view") || lower == "list_dir" { return "读取文件" }
        if lower.contains("write") || lower.contains("edit") || lower.contains("replace") { return "编辑文件" }
        if lower.contains("web_search") || lower.contains("search_web") { return "搜索网页" }
        if lower.contains("grep") || lower.contains("find") || lower.contains("search") { return "查找资料" }
        if lower == "bash" || lower.contains("command") || lower == "shell" { return "执行命令" }
        return "调用工具"
    }

    init(driver: DriverType, customJSONEvents: Bool = false) {
        self.driver = driver
        self.customJSONEvents = customJSONEvents
    }

    struct ParsedEvent {
        var textDelta: String?
        var progress: ReplyProgressEvent?
        var activity: String?
        var usageUpdated = false
        var observedEvent = false
        var outputEnded = false
    }

    private func plainLine(_ line: String) -> ParsedEvent {
        let chunk = customLineSeen ? "\n" + line : line
        customLineSeen = true
        accumulatedText += chunk
        return ParsedEvent(textDelta: chunk)
    }

    func consumePlainBytes(_ data: Data, final: Bool = false) -> String? {
        guard driver == .customCLI && !customJSONEvents else { return nil }
        lock.lock()
        defer { lock.unlock() }
        let delta = plainStream.consume(data, final: final)
        guard !delta.isEmpty else { return nil }
        accumulatedText += delta
        return delta
    }

    func consume(line: String) -> ParsedEvent {
        lock.lock()
        defer { lock.unlock() }

        if driver == .customCLI && !customJSONEvents { return plainLine(line) }
        guard line.first == "{",
              let data = line.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            if driver == .customCLI { return plainLine(line) }
            return ParsedEvent()
        }

        // Capture session / conversation / thread ID, actual runtime model & exact token/cache telemetry
        captureSessionId(from: json)
        captureRuntimeModel(from: json)
        let usageUpdated = captureTokenUsage(from: json)

        let previouslyFinished = _confirmedCompletion || _capturedError != nil
        let res: (textDelta: String?, progress: ReplyProgressEvent?, activity: String?)
        switch driver {
        case .agyCLI:
            res = consumeAgyEvent(json)
        case .codexCLI:
            res = consumeCodexEvent(json)
        case .opencodeCLI:
            res = consumeOpenCodeEvent(json)
        case .customCLI, .openAIAPI:
            let type = (json["type"] as? String ?? "").lowercased()
            if type == "progress" || type == "commentary" {
                let key = json["id"] as? String
                let progress: ReplyProgressEvent?
                if let delta = json["delta"] as? String {
                    progress = publicDelta(delta, key: key ?? "custom-progress")
                } else {
                    progress = publicStep(json["text"] as? String ?? "", key: key)
                }
                res = (nil, progress, nil)
            } else if Self.isThinkingEvent(type) ||
                        Self.isThinkingEvent((json["delta"] as? [String: Any])?["type"] as? String) {
                _receivedThinkingSignal = true
                res = (nil, .thinking, nil)
            } else {
                let g = consumeGenericEvent(json)
                res = (g.textDelta, nil, g.activity)
            }
        }
        let observedEvent = (json["type"] as? String)?.isEmpty == false
        // A terminal frame often arrives long before process cleanup or a usage trailer.
        // Only controls the typing indicator. Exit status still decides whether the turn succeeded.
        return ParsedEvent(textDelta: res.textDelta, progress: res.progress, activity: res.activity,
                           usageUpdated: usageUpdated, observedEvent: observedEvent,
                           outputEnded: !previouslyFinished && (_confirmedCompletion || _capturedError != nil))
    }

    func finalAccumulatedText() -> String {
        lock.lock()
        defer { lock.unlock() }
        if driver == .opencodeCLI {
            let cleanFinal = _openCodeFinalStopText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanFinal.isEmpty {
                return cleanFinal
            }
            let currentStep = _openCodeCurrentStepText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !currentStep.isEmpty {
                return currentStep
            }
        }
        return lastFullMessage.count > accumulatedText.count ? lastFullMessage : accumulatedText
    }

    // MARK: - 1. Antigravity CLI (`agy 1.5.30` --output-format stream-json)

    private func consumeAgyEvent(_ json: [String: Any]) -> (textDelta: String?, progress: ReplyProgressEvent?, activity: String?) {
        let agyEvent = (json["event"] as? String ?? "").lowercased()

        if agyEvent == "step_update", let step = json["step_update"] as? [String: Any] {
            if let cid = step["conversation_id"] as? String, !cid.isEmpty {
                _capturedSessionId = cid
            }
            let stepType = (step["step_type"] as? String ?? "").lowercased()
            let state = (step["state"] as? String ?? "").uppercased()

            let stepIndex = step["step_index"] as? Int
            let thought = (step["thinking_delta"] as? String) ?? (step["thought_delta"] as? String)
            if stepType == "thinking" || stepType == "thought" || stepType == "reasoning" {
                return (nil, thinkingSignal(thought ?? step["text_delta"] as? String), nil)
            }
            if stepType == "progress" || stepType == "commentary" {
                let key = "agy-step-\(stepIndex ?? -1)"
                if let delta = step["text_delta"] as? String { return (nil, publicDelta(delta, key: key), nil) }
                if let text = step["text"] as? String { return (nil, publicStep(text, key: key), nil) }
                return (nil, nil, nil)
            }
            if stepType == "agent_response" {
                let text = step["text_delta"] as? String
                var progress = thinkingSignal(thought)
                if let text, !text.isEmpty {
                    if let stepIndex, let previous = agyResponseStep, previous != stepIndex {
                        progress = moveDraftToProgress() ?? progress
                    }
                    agyResponseStep = stepIndex
                    accumulatedText += text
                }
                return (text, progress, nil)
            }

            if stepType == "tool" {
                let toolInfo = step["tool_info"] as? [String: Any]
                let toolName = (step["tool_name"] as? String)
                    ?? (toolInfo?["name"] as? String)
                    ?? "工具"
                if state == "ERROR" || state == "FAILED" || state == "DENIED" {
                    let errMsg = (step["error"] as? String) ?? (toolInfo?["error"] as? String) ?? "工具调用失败（\(state)）"
                    _capturedToolError = "工具 \(toolName) 执行失败：\(errMsg)"
                    return (nil, nil, nil)
                }
                if state == "ACTIVE" {
                    let stepIdx = (step["step_index"] as? Int).map(String.init) ?? ""
                    let dedupeKey = "agy-tool-\(stepIdx)-\(toolName)"
                    guard !seenActivityKeys.contains(dedupeKey) else { return (nil, nil, nil) }
                    seenActivityKeys.insert(dedupeKey)

                    return (nil, moveDraftToProgress(), toolLabel(toolName))
                }
            }

            return (nil, nil, nil)
        }

        if agyEvent == "result", let res = json["result"] as? [String: Any] {
            if let cid = res["conversation_id"] as? String, !cid.isEmpty {
                _capturedSessionId = cid
            }

            let status = (res["status"] as? String ?? "").uppercased()
            _confirmedCompletion = ["SUCCESS", "OK", "COMPLETED"].contains(status)
            if !_confirmedCompletion {
                _capturedError = (res["error"] as? String)
                    ?? ((res["error"] as? [String: Any])?["message"] as? String)
                    ?? (res["message"] as? String)
                    ?? "agy 未确认本轮成功（\(status.isEmpty ? "状态未知" : status)）。"
            }
            let response = (res["response"] as? String) ?? ""
            if let denied = res["denied_actions"] as? [[String: Any]], !denied.isEmpty,
               accumulatedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               response.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let names = denied.compactMap { ($0["display_name"] as? String) ?? ($0["action"] as? String) }.joined(separator: "、")
                _capturedError = "无头模式下权限被拒（\(names.isEmpty ? "工具调用" : names)），当前只读/受限模式不允许执行该操作。"
            }
            if !response.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               (_confirmedCompletion || accumulatedText.isEmpty), response != accumulatedText {
                let old = accumulatedText
                accumulatedText = response
                if old.isEmpty { return (response, nil, nil) }
                if (response as NSString).hasPrefix(old) {
                    return ((response as NSString).substring(from: old.utf16.count), nil, nil)
                }
                return (nil, .replaceDraft(response), nil)
            }
            return (nil, nil, nil)
        }

        if agyEvent == "error" {
            _capturedError = (json["error"] as? String) ?? (json["message"] as? String) ?? "agy 报告本轮失败。"
            return (nil, nil, nil)
        }

        guard !Self.isThinkingEvent(agyEvent), !Self.isThinkingEvent(json["type"] as? String) else {
            _receivedThinkingSignal = true
            return (nil, .thinking, nil)
        }
        let g = consumeGenericEvent(json)
        return (g.textDelta, nil, g.activity)
    }

    // MARK: - 2. Codex CLI (`codex-cli 0.174.0` exec --json)

    private func consumeCodexEvent(_ json: [String: Any]) -> (textDelta: String?, progress: ReplyProgressEvent?, activity: String?) {
        let eventType = (json["type"] as? String ?? "").lowercased()

        if eventType == "turn.completed" {
            _confirmedCompletion = true
            return (nil, nil, nil)
        }
        if eventType == "error" || eventType == "turn.failed" {
            let errObj = json["error"] as? [String: Any]
            let msg = (json["message"] as? String)
                ?? (errObj?["message"] as? String)
                ?? (json["error"] as? String)
            // The CLI owns reconnection. A numbered notice alone is not a
            // terminal frame. A genuine error or a missing turn.completed still fails.
            if eventType == "error", _capturedError == nil, !_confirmedCompletion, let msg,
               msg.utf8.count <= 96,
               msg.range(of: #"(?i)^\s*reconnecting(?:\.{3}|…)?\s+[0-9]{1,3}/[0-9]{1,3}\s*$"#,
                         options: .regularExpression) != nil {
                sawCodexReconnect = true
                return (nil, nil, "Codex 正在重新连接…")
            }
            // Some versions emit a detailed error followed by a generic turn.failed.
            // Keep the diagnostic that explains how the user can recover.
            if let msg, !msg.isEmpty, _capturedError.flatMap(CodexRejection.model(in:)) == nil {
                _capturedError = msg
            } else if _capturedError == nil {
                _capturedError = "Codex 报告本轮失败。"
            }
            return (nil, nil, nil)
        }

        guard let item = json["item"] as? [String: Any] else {
            return (nil, nil, nil)
        }

        let itemType = (item["type"] as? String ?? "").lowercased()
        let itemId = (item["id"] as? String) ?? ""

        if itemType == "agent_message" || itemType == "message" {
            let phase = (item["phase"] as? String ?? json["phase"] as? String ?? "").lowercased()
            let blocks = item["content"] as? [[String: Any]] ?? []
            let text = item["text"] as? String ?? blocks.compactMap { block -> String? in
                let channel = block["type"] as? String ?? "text"
                return ["text", "output_text"].contains(channel) ? block["text"] as? String : nil
            }.joined()
            guard !text.isEmpty else { return (nil, nil, nil) }
            if phase == "commentary" || phase == "progress" {
                return (nil, publicStep(text, key: itemId), nil)
            }
            guard phase.isEmpty || phase == "final_answer" || phase == "final" else { return (nil, nil, nil) }
            guard !finishedCodexIDs.contains(itemId) else { return (nil, nil, nil) }
            let fresh = !itemId.isEmpty && codexLastAnswerID != nil && codexLastAnswerID != itemId
            var promotion: ReplyProgressEvent?
            if fresh && codexDraftMayBeProgress {
                promotion = moveDraftToProgress()
            } else if fresh {
                setLastFullMessage("", length: 0)
            }
            codexDraftMayBeProgress = phase.isEmpty
            // A new snapshot for the same item can revise a previous word instead of extending it.
            if !itemId.isEmpty, codexLastAnswerID == itemId, !lastFullMessage.isEmpty,
               !(text as NSString).hasPrefix(lastFullMessage) {
                let previous = accumulatedText as NSString
                accumulatedText = previous.substring(to: max(0, previous.length - lastFullMessageUTF16Count)) + text
                setLastFullMessage(text, length: (text as NSString).length)
                return (nil, .replaceDraft(accumulatedText), nil)
            }
            codexLastAnswerID = itemId
            return (computeDelta(newText: text), promotion, nil)
        }

        if itemType == "reasoning" {
            let summary = (item["summary"] as? [[String: Any]])?.compactMap { block -> String? in
                guard block["type"] as? String == "summary_text" else { return nil }
                return block["text"] as? String
            }.joined(separator: " ") ?? item["summary"] as? String
            if let summary, !summary.isEmpty {
                return (nil, publicStep(summary, key: itemId), nil)
            }
            return (nil, thinkingSignal(item["text"] as? String, snapshotID: itemId), nil)
        }

        let label: String
        switch itemType {
        case "command_execution":
            let status = (item["status"] as? String ?? "").lowercased()
            let exitCode = item["exit_code"] as? Int
            if status == "failed" || (exitCode != nil && exitCode != 0) {
                _capturedToolError = "命令执行失败（退出码 \(exitCode ?? -1)）。"
            }
            label = "执行命令"
        case "file_change": label = "编辑工作区文件"
        case "web_search": label = "搜索网页"
        case "mcp_tool_call", "dynamic_tool_call": label = "调用工具"
        case "collab_tool_call": label = "协调成员"
        case "todo_list": label = "更新任务清单"
        default: return (nil, nil, nil)
        }
        guard itemId.isEmpty || seenActivityKeys.insert("codex-\(itemId)").inserted else { return (nil, nil, nil) }
        // Older exec --json omits phase. A tool call closes the preceding public work update.
        return (nil, codexDraftMayBeProgress ? moveDraftToProgress() : nil, label)
    }

    // MARK: - 3. OpenCode CLI (`opencode 1.19.6` run --format json)

    private func consumeOpenCodeEvent(_ json: [String: Any]) -> (textDelta: String?, progress: ReplyProgressEvent?, activity: String?) {
        let eventType = (json["type"] as? String ?? "").lowercased()

        if eventType == "step_start" {
            _confirmedCompletion = false
            _openCodeFinalStopText = ""
            resetOpenCodeStep()
            return (nil, nil, nil)
        }

        if eventType == "step_finish" {
            let part = json["part"] as? [String: Any]
            let reason = (part?["reason"] as? String ?? "").lowercased()
            let stepText = _openCodeCurrentStepText.trimmingCharacters(in: .whitespacesAndNewlines)
            if reason == "stop" {
                _confirmedCompletion = true
                if !stepText.isEmpty { _openCodeFinalStopText = stepText }
            } else if ["length", "error", "content-filter", "content_filter"].contains(reason) {
                _capturedError = "OpenCode 提前结束本轮（\(reason)），已保留收到的内容。"
            }
            let progress = reason == "tool-calls" ? moveDraftToProgress() : nil
            resetOpenCodeStep()
            return (nil, progress, nil)
        }

        if eventType == "error" {
            _capturedError = (json["error"] as? String) ?? ((json["error"] as? [String: Any])?["message"] as? String)
                ?? (json["message"] as? String) ?? "OpenCode 报告本轮失败。"
            return (nil, nil, nil)
        }

        if let part = json["part"] as? [String: Any] {
            let partType = (part["type"] as? String ?? eventType).lowercased()
            if ["reasoning", "thought", "thinking"].contains(partType) || eventType == "reasoning" {
                return (nil, thinkingSignal(part["text"] as? String, snapshotID: part["id"] as? String), nil)
            }
            if partType == "text", let text = part["text"] as? String, !text.isEmpty {
                let key = part["id"] as? String ?? ""
                let previous = parts[key]
                if previous == nil {
                    partOrder.append(key)
                    setLastFullMessage("", length: 0)
                }
                parts[key] = text
                if partOrder.last != key || previous.map({ !(text as NSString).hasPrefix($0) }) == true {
                    accumulatedText = _openCodeCurrentStepText
                    if let latest = partOrder.last, let snapshot = parts[latest] {
                        setLastFullMessage(snapshot, length: snapshot.utf16.count)
                    }
                    return (nil, .replaceDraft(accumulatedText), nil)
                }
                return (computeDelta(newText: text), nil, nil)
            }
            if partType == "tool" || eventType == "tool_use" {
                let toolName = (part["tool"] as? String) ?? (part["name"] as? String) ?? "工具"
                let state = part["state"] as? [String: Any]
                let status = (state?["status"] as? String ?? "").lowercased()
                if status == "error",
                   let toolErr = (state?["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !toolErr.isEmpty {
                    _capturedToolError = "工具 \(toolName) 执行失败：\(toolErr)"
                    let errLower = toolErr.lowercased()
                    if errLower.contains("rejected permission") || errLower.contains("permission denied") {
                        _capturedError = "工具 \(toolName) 被权限拦截：\(toolErr)"
                    }
                }
                if let id = part["id"] as? String, !id.isEmpty,
                   !seenActivityKeys.insert("oc-tool-\(id)").inserted { return (nil, nil, nil) }
                let progress = moveDraftToProgress()
                if progress != nil { resetOpenCodeStep() }
                return (nil, progress, toolLabel(toolName))
            }
        }

        if ["thinking", "thought", "reasoning"].contains(eventType) {
            return (nil, thinkingSignal(json["text"] as? String), nil)
        }
        if let text = json["text"] as? String, !text.isEmpty {
            return (computeDelta(newText: text), nil, nil)
        }

        return (nil, nil, nil)
    }

    // MARK: - Generic Fallback

    private static func isThinkingEvent(_ name: String?) -> Bool {
        guard let name else { return false }
        return switch name.lowercased() {
        case "thinking", "thought", "reasoning", "thinking_delta", "thought_delta", "reasoning_delta",
             "reasoning_content", "reasoning_content_delta", "response.reasoning_text.delta": true
        default: false
        }
    }

    private func consumeGenericEvent(_ json: [String: Any]) -> (textDelta: String?, activity: String?) {
        let eventType = (json["type"] as? String ?? json["event"] as? String ?? "").lowercased()
        // Untyped streams remain compatible. Typed deltas have to identify an answer channel.
        let answer = ["", "delta", "assistant", "message", "message_delta", "content_delta", "content_block_delta",
                      "text", "text_delta", "output_text", "response.output_text.delta", "result"].contains(eventType)
        if answer, let deltaObj = json["delta"] as? [String: Any],
           ["", "text", "text_delta", "output_text"].contains((deltaObj["type"] as? String ?? "").lowercased()),
           let text = deltaObj["text"] as? String, !text.isEmpty {
            accumulatedText += text
            return (text, nil)
        }
        if answer, let deltaStr = json["delta"] as? String, !deltaStr.isEmpty {
            accumulatedText += deltaStr
            return (deltaStr, nil)
        }

        if eventType == "assistant" || eventType == "message" || eventType == "result" || eventType == "text" {
            if let resultStr = json["result"] as? String, !resultStr.isEmpty {
                return (computeDelta(newText: resultStr), nil)
            }
            if let text = json["text"] as? String, !text.isEmpty {
                return (computeDelta(newText: text), nil)
            }
            if let msg = json["message"] as? [String: Any] {
                if let contentStr = msg["content"] as? String, !contentStr.isEmpty {
                    return (computeDelta(newText: contentStr), nil)
                }
                if let blocks = msg["content"] as? [[String: Any]] {
                    var extractedText = ""
                    var toolLabel: String? = nil
                    for block in blocks {
                        let btype = (block["type"] as? String ?? "").lowercased()
                        if btype == "text", let t = block["text"] as? String {
                            extractedText += t
                        } else if btype == "tool_use", let n = block["name"] as? String {
                            toolLabel = self.toolLabel(n)
                        }
                    }
                    let d = extractedText.isEmpty ? nil : computeDelta(newText: extractedText)
                    return (d, toolLabel)
                }
            }
        }

        return (nil, nil)
    }

    // MARK: - Helpers

    private func captureSessionId(from json: [String: Any]) {
        for key in ["conversation_id", "conversationId", "thread_id", "threadId", "session_id", "sessionID"] {
            if let sid = json[key] as? String, !sid.isEmpty {
                _capturedSessionId = sid
            }
        }
        if let part = json["part"] as? [String: Any], let sid = part["sessionID"] as? String, !sid.isEmpty {
            _capturedSessionId = sid
        }
        if let step = json["step_update"] as? [String: Any], let sid = step["conversation_id"] as? String, !sid.isEmpty {
            _capturedSessionId = sid
        }
        if let res = json["result"] as? [String: Any], let sid = res["conversation_id"] as? String, !sid.isEmpty {
            _capturedSessionId = sid
        }
    }

    private func captureRuntimeModel(from json: [String: Any]) {
        for key in ["model", "modelID", "model_id"] {
            if let m = json[key] as? String, !m.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                _capturedModel = m.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        let nestedKeys = ["init", "result", "step_update", "part", "session", "turn", "item", "metadata"]
        for containerKey in nestedKeys {
            if let obj = json[containerKey] as? [String: Any] {
                for key in ["model", "modelID", "model_id"] {
                    if let m = obj[key] as? String, !m.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        _capturedModel = m.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
            }
        }
    }

    /// Extracts exact token & prompt-cache telemetry normalized across agy, codex, and opencode JSON streams.
    @discardableResult
    private func captureTokenUsage(from json: [String: Any]) -> Bool {
        func intVal(_ obj: [String: Any]?, _ key: String) -> Int {
            if let v = obj?[key] as? Int { return v }
            if let v = obj?[key] as? Double, let exact = Int(exactly: v.rounded(.towardZero)) { return exact }
            return 0
        }

        switch driver {
        case .agyCLI:
            if let resultUsage = (json["result"] as? [String: Any])?["usage"] as? [String: Any] {
                let inp = intVal(resultUsage, "input_tokens")
                let out = intVal(resultUsage, "output_tokens")
                let think = intVal(resultUsage, "thinking_tokens")
                let cacheRead = intVal(resultUsage, "cache_read_tokens")
                let cacheWrite = intVal(resultUsage, "cache_write_tokens")
                let tot = intVal(resultUsage, "total_tokens")
                let snap = TokenUsageSnapshot(
                    inputTokens: max(inp, cacheRead),
                    outputTokens: out,
                    thinkingTokens: think,
                    cacheReadTokens: cacheRead,
                    cacheWriteTokens: cacheWrite,
                    totalTokens: tot > 0 ? tot : (inp + out)
                )
                if snap.hasData {
                    _capturedUsage = snap
                    return true
                }
            } else if let stepUsage = (json["step_update"] as? [String: Any])?["usage"] as? [String: Any] ?? json["usage"] as? [String: Any] {
                let inp = intVal(stepUsage, "input_tokens")
                let out = intVal(stepUsage, "output_tokens")
                let think = intVal(stepUsage, "thinking_tokens")
                let cacheRead = intVal(stepUsage, "cache_read_tokens")
                let cacheWrite = intVal(stepUsage, "cache_write_tokens")
                let tot = intVal(stepUsage, "total_tokens")
                if inp > 0 || out > 0 || think > 0 {
                    _agyAccumulatedUsage.inputTokens += max(inp, cacheRead)
                    _agyAccumulatedUsage.outputTokens += out
                    _agyAccumulatedUsage.thinkingTokens += think
                    _agyAccumulatedUsage.cacheReadTokens += cacheRead
                    _agyAccumulatedUsage.cacheWriteTokens += cacheWrite
                    _agyAccumulatedUsage.totalTokens += (tot > 0 ? tot : (inp + out))
                    return true
                }
            }
            return false

        case .codexCLI:
            let usageObj = json["usage"] as? [String: Any]
                ?? (json["payload"] as? [String: Any])?["usage"] as? [String: Any]
                ?? (json["turn"] as? [String: Any])?["usage"] as? [String: Any]
            if let u = usageObj {
                let inp = intVal(u, "input_tokens")
                let cached = intVal(u, "cached_input_tokens") > 0 ? intVal(u, "cached_input_tokens") : intVal(u, "cache_read_tokens")
                let out = intVal(u, "output_tokens")
                let think = intVal(u, "reasoning_output_tokens") > 0 ? intVal(u, "reasoning_output_tokens") : intVal(u, "thinking_tokens")
                let tot = intVal(u, "total_tokens")
                let snap = TokenUsageSnapshot(
                    inputTokens: max(inp, cached),
                    outputTokens: out,
                    thinkingTokens: think,
                    cacheReadTokens: cached,
                    cacheWriteTokens: 0,
                    totalTokens: tot > 0 ? tot : (inp + out)
                )
                if snap.hasData {
                    _capturedUsage = snap
                    return true
                }
            }
            return false

        case .opencodeCLI:
            // OpenCode emits per-step token stats on `step_finish` (`part.tokens` + `part.cost`), where
            // `tokens.input` excludes `cache.read` & `cache.write`. Accumulate across all tool steps!
            let part = json["part"] as? [String: Any]
            if let tokens = (part?["tokens"] as? [String: Any]) ?? (json["tokens"] as? [String: Any]) {
                let rawInput = intVal(tokens, "input")
                let out = intVal(tokens, "output")
                let reasoning = intVal(tokens, "reasoning")
                let cacheObj = tokens["cache"] as? [String: Any]
                let cacheRead = intVal(cacheObj, "read")
                let cacheWrite = intVal(cacheObj, "write")
                let normalizedInput = rawInput + cacheRead + cacheWrite
                let tot = intVal(tokens, "total")
                let stepTotal = tot > 0 ? tot : (normalizedInput + out + reasoning)
                let stepCost = (part?["cost"] as? Double) ?? (json["cost"] as? Double)

                if stepTotal > 0 || normalizedInput > 0 || out > 0 || reasoning > 0 {
                    _openCodeAccumulatedUsage.inputTokens += normalizedInput
                    _openCodeAccumulatedUsage.outputTokens += out
                    _openCodeAccumulatedUsage.thinkingTokens += reasoning
                    _openCodeAccumulatedUsage.cacheReadTokens += cacheRead
                    _openCodeAccumulatedUsage.cacheWriteTokens += cacheWrite
                    _openCodeAccumulatedUsage.totalTokens += stepTotal
                    if let c = stepCost {
                        _openCodeAccumulatedUsage.costUSD = (_openCodeAccumulatedUsage.costUSD ?? 0) + c
                    }
                    return true
                }
            }
            return false

        case .customCLI, .openAIAPI:
            if let u = json["usage"] as? [String: Any] {
                let inp = intVal(u, "input_tokens") > 0 ? intVal(u, "input_tokens") : intVal(u, "prompt_tokens")
                let out = intVal(u, "output_tokens") > 0 ? intVal(u, "output_tokens") : intVal(u, "completion_tokens")
                let cached = intVal(u, "cache_read_tokens") > 0 ? intVal(u, "cache_read_tokens") : intVal(u, "cached_input_tokens")
                let tot = intVal(u, "total_tokens")
                let snap = TokenUsageSnapshot(
                    inputTokens: max(inp, cached),
                    outputTokens: out,
                    thinkingTokens: intVal(u, "thinking_tokens"),
                    cacheReadTokens: cached,
                    cacheWriteTokens: 0,
                    totalTokens: tot > 0 ? tot : (inp + out)
                )
                if snap.hasData {
                    _capturedUsage = snap
                    return true
                }
            }
            return false
        }
    }

    private func computeDelta(newText: String) -> String? {
        let new = newText as NSString
        // Literal (UTF-16) prefix test: also keeps emoji ZWJ sequences / combining marks that are split across
        // two snapshots on the delta path instead of re-appending the whole text as a new paragraph.
        if !lastFullMessage.isEmpty, new.length >= lastFullMessageUTF16Count, new.hasPrefix(lastFullMessage) {
            let delta = new.substring(from: lastFullMessageUTF16Count)
            setLastFullMessage(newText, length: new.length)
            accumulatedText += delta
            return delta.isEmpty ? nil : delta
        }
        if newText == lastFullMessage {
            return nil
        }
        if accumulatedText.isEmpty {
            setLastFullMessage(newText, length: new.length)
            accumulatedText = newText
            return newText
        }
        let sep = accumulatedText.hasSuffix("\n") ? "\n" : "\n\n"
        setLastFullMessage(newText, length: new.length)
        accumulatedText += sep + newText
        return sep + newText
    }

    private func setLastFullMessage(_ text: String, length: Int) {
        lastFullMessage = text
        lastFullMessageUTF16Count = length
    }
}
