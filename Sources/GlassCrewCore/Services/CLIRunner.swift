import Darwin
import Foundation
import Synchronization

/// Live handle for an active CLI or API run, exposing kill control and rolling telemetry for Watchdog.
final class ActiveRunHandle: Sendable {
    let agentId: String
    let roomId: UUID
    let startedAt: Date = Date()

    private struct State: Sendable {
        var cancelNetwork: (@Sendable () -> Void)?
        var isCancelled = false
        var killedByWatchdog = false
        var lastProgressAt = ContinuousClock.now
        var progressGeneration: UInt64 = 0
        var recentActivities: [String] = []
        var outputTail = ""
        var stderrTail = ""

        mutating func markProgress() {
            lastProgressAt = .now
            progressGeneration &+= 1
        }
    }

    private let startedInstant = ContinuousClock.now
    private let state = Mutex(State())

    init(agentId: String, roomId: UUID) {
        self.agentId = agentId
        self.roomId = roomId
    }

    func attachNetwork(_ cancel: @escaping @Sendable () -> Void) {
        let cancelled = state.withLock {
            $0.cancelNetwork = cancel
            return $0.isCancelled
        }
        if cancelled { cancel() }
    }

    func detachNetwork() {
        state.withLock { $0.cancelNetwork = nil }
    }

    func recordActivity(_ text: String) {
        state.withLock {
            $0.markProgress()
            $0.recentActivities.append(text)
            if $0.recentActivities.count > 40 {
                $0.recentActivities.removeFirst($0.recentActivities.count - 40)
            }
        }
    }

    func appendOutput(_ chunk: String) {
        state.withLock {
            $0.markProgress()
            $0.outputTail += chunk
            if $0.outputTail.count > 4000 {
                $0.outputTail = String($0.outputTail.suffix(4000))
            }
        }
    }

    func appendStderr(_ chunk: String) {
        state.withLock {
            $0.stderrTail += chunk
            if $0.stderrTail.count > 2000 {
                $0.stderrTail = String($0.stderrTail.suffix(2000))
            }
        }
    }

    func setStderrSummary(_ summary: String) {
        state.withLock { $0.stderrTail = summary }
    }

    func recordProgress() { state.withLock { $0.markProgress() } }

    var progressVersion: UInt64 { state.withLock { $0.progressGeneration } }

    var isCancelled: Bool { state.withLock { $0.isCancelled } }

    var killedByWatchdog: Bool { state.withLock { $0.killedByWatchdog } }

    func cancel(byWatchdog: Bool = false) {
        _ = cancel(expectedProgress: nil, byWatchdog: byWatchdog)
    }

    func cancelIfNoProgress(since version: UInt64, byWatchdog: Bool) -> Bool {
        cancel(expectedProgress: version, byWatchdog: byWatchdog)
    }

    private func cancel(expectedProgress: UInt64?, byWatchdog: Bool) -> Bool {
        let work = state.withLock { value -> (accepted: Bool, stopNetwork: (@Sendable () -> Void)?) in
            guard !value.isCancelled, expectedProgress.map({ $0 == value.progressGeneration }) ?? true else {
                return (false, nil)
            }
            value.isCancelled = true
            value.killedByWatchdog = byWatchdog
            return (true, value.cancelNetwork)
        }
        work.stopNetwork?()
        return work.accepted
    }

    func telemetrySnapshot() -> (elapsedSeconds: Int, idleSeconds: Int, activities: [String], outputTail: String, stderrTail: String) {
        state.withLock {
            let now = ContinuousClock.now
            return (
                Int(startedInstant.duration(to: now).components.seconds),
                Int($0.lastProgressAt.duration(to: now).components.seconds),
                $0.recentActivities,
                $0.outputTail,
                $0.stderrTail
            )
        }
    }
}

/// Executes agy, codex, opencode, custom CLI, and OpenAI-compatible API calls with live streaming.
final class CLIRunner: Sendable {
    static let shared = CLIRunner()

    private let openCodeFirstEventDelay: Duration
    private let apiSession: URLSession

    init(openCodeFirstEventDelay: Duration = .seconds(30)) {
        self.openCodeFirstEventDelay = openCodeFirstEventDelay

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 120
        configuration.timeoutIntervalForResource = 600
        configuration.waitsForConnectivity = false
        apiSession = URLSession(configuration: configuration)
    }

    func run(
        agent: AgentConfig,
        prompt: String,
        workingDirectory: URL,
        sessionId: String?,
        readOnly: Bool = false,
        permissionMode: ExecutionPermissionMode = .auto,
        handle: ActiveRunHandle,
        onStreamDelta: @escaping @Sendable (String) -> Void,
        onActivity: @escaping @Sendable (String) -> Void,
        onThinkingDelta: @escaping @Sendable (String) -> Void = { _ in },
        onUsageUpdate: @escaping @Sendable (TokenUsageSnapshot) -> Void = { _ in }
    ) async -> RunnerResult {
        guard !handle.isCancelled, !Task.isCancelled else {
            return RunnerResult(finalText: "", sessionId: sessionId, activities: [], errorKind: .cancelled,
                                errorMessage: "已停止", durationSeconds: 0)
        }
        switch agent.driver {
        case .openAIAPI:
            let task = Task {
                await runOpenAIAPI(agent: agent, prompt: prompt, handle: handle,
                                   onStreamDelta: onStreamDelta, onActivity: onActivity,
                                   onThinkingDelta: onThinkingDelta, onUsageUpdate: onUsageUpdate)
            }
            handle.attachNetwork { task.cancel() }
            defer { handle.detachNetwork() }
            return await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                handle.cancel()
            }
        case .agyCLI, .codexCLI, .opencodeCLI, .customCLI:
            return await runLocalCLI(
                agent: agent,
                prompt: prompt,
                workingDirectory: workingDirectory,
                sessionId: sessionId,
                readOnly: readOnly,
                permissionMode: permissionMode,
                handle: handle,
                onStreamDelta: onStreamDelta,
                onActivity: onActivity,
                onThinkingDelta: onThinkingDelta,
                onUsageUpdate: onUsageUpdate
            )
        }
    }

    // MARK: - Local CLI Driver (QuotaView-native: preserves real CLI home & hooks)

    private func runLocalCLI(
        agent: AgentConfig,
        prompt: String,
        workingDirectory: URL,
        sessionId: String?,
        readOnly: Bool,
        permissionMode: ExecutionPermissionMode,
        handle: ActiveRunHandle,
        onStreamDelta: @escaping @Sendable (String) -> Void,
        onActivity: @escaping @Sendable (String) -> Void,
        onThinkingDelta: @escaping @Sendable (String) -> Void,
        onUsageUpdate: @escaping @Sendable (TokenUsageSnapshot) -> Void
    ) async -> RunnerResult {
        let start = Date()
        let canonicalWorkingDir = workingDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let effectiveMode: ExecutionPermissionMode = readOnly ? .safe : permissionMode

        let executablePath: String
        var arguments: [String] = []
        var stdinPrompt: Data?
        var customPrompt: String?
        var codexLastMsgURL: URL? = nil
        let trimmedModel = agent.modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedEffort = (agent.reasoningEffort ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        switch agent.driver {
        case .agyCLI:
            guard let bin = EnvironmentResolver.shared.resolveBinary(for: .agyCLI, overridePath: agent.binaryPath) else {
                return missingBinaryResult("未找到本机 agy CLI，请先安装或检查路径。", start: start)
            }
            executablePath = bin
            switch effectiveMode {
            case .safe:
                arguments = ["--output-format", "stream-json", "--mode", "plan", "--sandbox"]
            case .auto:
                // Workspace sandboxed auto execution (terminal restrictions active via --sandbox)
                arguments = ["--output-format", "stream-json", "--mode", "accept-edits", "--sandbox", "--dangerously-skip-permissions"]
            case .turbo:
                // Full unsandboxed execution
                arguments = ["--output-format", "stream-json", "--mode", "accept-edits", "--dangerously-skip-permissions"]
            }
            if !trimmedModel.isEmpty {
                arguments += ["--model", trimmedModel]
            }
            if !trimmedEffort.isEmpty {
                arguments += ["--effort", trimmedEffort]
            }
            if let sid = sessionId, !sid.isEmpty {
                arguments += ["--resume", sid]
            }
            if prompt.utf8.count > 64 * 1024 || prompt.utf8.contains(0) {
                // Antigravity's documented headless stream accepts one user message per stdin line.
                let message = ["event": "user", "message": ["content": prompt]] as [String: Any]
                guard var line = try? JSONSerialization.data(withJSONObject: message) else {
                    return missingBinaryResult("无法编码发送给 agy 的长消息。", start: start)
                }
                line.append(0x0A)
                arguments += ["--input-format", "stream-json"]
                stdinPrompt = line
            } else {
                arguments.append("-p=\(prompt)")
            }

        case .codexCLI:
            guard let bin = EnvironmentResolver.shared.resolveBinary(for: .codexCLI, overridePath: agent.binaryPath) else {
                return missingBinaryResult("未找到本机 codex CLI，请先安装或检查路径。", start: start)
            }
            executablePath = bin
            let tmpFile = FileManager.default.temporaryDirectory.appendingPathComponent("gc-codex-\(UUID().uuidString).txt")
            codexLastMsgURL = tmpFile

            let sandboxMode: String
            switch effectiveMode {
            case .safe: sandboxMode = "read-only"
            case .auto: sandboxMode = "workspace-write"
            case .turbo: sandboxMode = "danger-full-access"
            }

            if let sid = sessionId, !sid.isEmpty {
                arguments = ["--search", "exec", "resume", "--json"]
                if effectiveMode == .turbo {
                    arguments.append("--dangerously-bypass-approvals-and-sandbox")
                } else {
                    arguments += ["-c", "approval_policy=\"never\"", "-c", "sandbox_mode=\"\(sandboxMode)\""]
                }
                if !trimmedEffort.isEmpty {
                    arguments += ["-c", "model_reasoning_effort=\"\(trimmedEffort)\""]
                }
                arguments += ["--skip-git-repo-check", "--trust", "-o", tmpFile.path]
                if !trimmedModel.isEmpty {
                    arguments += ["-m", trimmedModel]
                }
                arguments += [sid, "-"]
                stdinPrompt = Data(prompt.utf8)
            } else {
                arguments = ["--search", "exec", "--json", "-C", canonicalWorkingDir.path]
                if effectiveMode == .turbo {
                    arguments.append("--dangerously-bypass-approvals-and-sandbox")
                } else {
                    arguments += ["-s", sandboxMode, "-c", "approval_policy=\"never\""]
                }
                if !trimmedEffort.isEmpty {
                    arguments += ["-c", "model_reasoning_effort=\"\(trimmedEffort)\""]
                }
                arguments += ["--skip-git-repo-check", "--trust", "--color", "never", "-o", tmpFile.path]
                if !trimmedModel.isEmpty {
                    arguments += ["-m", trimmedModel]
                }
                arguments.append("-")
                stdinPrompt = Data(prompt.utf8)
            }

        case .opencodeCLI:
            guard let bin = EnvironmentResolver.shared.resolveBinary(for: .opencodeCLI, overridePath: agent.binaryPath) else {
                return missingBinaryResult("未找到本机 opencode CLI，请先安装或检查路径。", start: start)
            }
            executablePath = bin
            // Verified against opencode 1.19.6:
            // --pure skips per-folder `.opencode/node_modules` & `.gitignore` bootstrap (10x faster & safe in read-only sandbox)
            // --thinking streams reasoning parts; --dir pins instance root to canonicalWorkingDir
            arguments = ["run", "--format", "json", "--thinking", "--dir", canonicalWorkingDir.path]
            if !trimmedModel.isEmpty {
                arguments += ["--model", trimmedModel]
            }
            if !trimmedEffort.isEmpty {
                arguments += ["--variant", trimmedEffort]
            }
            if let sid = sessionId, !sid.isEmpty {
                arguments += ["--session", sid]
            }
            // OpenCode combines positional arguments with stdin. Supply a single source for the prompt.
            stdinPrompt = Data(prompt.utf8)

        case .customCLI:
            executablePath = "/bin/zsh"
            let template = agent.customCommandTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !template.isEmpty else {
                return missingBinaryResult("自定义 CLI 命令模板为空，请在成员设置中填写。", start: start)
            }
            guard !prompt.utf8.contains(0) else {
                return missingBinaryResult("自定义 CLI 无法接收包含 NUL 的消息。请改用支持标准输入的成员。", start: start)
            }
            customPrompt = prompt
            // Use non-login -c so shell profiles cannot override the working directory.
            arguments = ["-c", Self.expandCustomCLITemplate(template)]

        case .openAIAPI:
            return missingBinaryResult("内部驱动路由错误。", start: start)
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async { [arguments, stdinPrompt, codexLastMsgURL, customPrompt] in
                    defer {
                        if let codexLastMsgURL { try? FileManager.default.removeItem(at: codexLastMsgURL) }
                    }
                    var environment = EnvironmentResolver.shared.resolvedEnvironment()
                    if let customPrompt { environment[Self.customPromptVariable] = customPrompt }
                    var launchURL = URL(fileURLWithPath: executablePath)
                    var launchArguments = arguments
                    if agent.driver == .opencodeCLI {
                        if effectiveMode == .safe || environment["CRACKCREW_OPENCODE_PLUGINS"] != "1" {
                            launchArguments.insert("--pure", at: 1)
                        }
                        guard let permissionJSON = Self.openCodePermissionEnvironmentValue(
                            mode: effectiveMode,
                            workingDirectory: workingDirectory,
                            existingValue: environment["OPENCODE_PERMISSION"]
                        ) else {
                            continuation.resume(returning: self.missingBinaryResult("无法配置 OpenCode 无头权限。", start: start))
                            return
                        }
                        environment["OPENCODE_PERMISSION"] = permissionJSON
                    }
                    if effectiveMode != .turbo && (agent.driver == .opencodeCLI || agent.driver == .customCLI) {
                        guard let profile = WorkspaceSandbox.profile(mode: effectiveMode, directory: canonicalWorkingDir,
                                                                     driver: agent.driver, environment: environment) else {
                            continuation.resume(returning: self.missingBinaryResult("这个成员无法启用当前权限档位。请检查系统沙盒是否可用。", start: start))
                            return
                        }
                        launchURL = WorkspaceSandbox.executable
                        launchArguments = ["-p", profile, executablePath] + launchArguments
                    }

                    let parser = StreamEventParser(driver: agent.driver)
                    var capturedActivities: [ToolActivity] = []
                    var rawStderr = Data()
                    var stdoutLineBuffer = Data()
                    var stdoutScannedBytes = 0
                    var waitingForOpenCodeEvent = agent.driver == .opencodeCLI
                    var firstEventDeadline: ContinuousClock.Instant?
                    var stderrSummary: String?
                    func consume(_ line: String) {
                        let parsed = parser.consume(line: line)
                        if parsed.observedEvent { waitingForOpenCodeEvent = false }
                        if let thinking = parsed.thinkingDelta, !thinking.isEmpty {
                            handle.recordProgress()
                            onThinkingDelta(thinking)
                        }
                        if let delta = parsed.textDelta, !delta.isEmpty {
                            handle.appendOutput(delta)
                            onStreamDelta(delta)
                        }
                        if let activity = parsed.activity, !activity.isEmpty {
                            handle.recordActivity(activity)
                            capturedActivities.append(ToolActivity(label: activity))
                            onActivity(activity)
                        }
                        if parsed.usageUpdated, let snap = parser.capturedUsage {
                            handle.recordProgress()
                            onUsageUpdate(snap)
                        }
                    }

                    let execution: Subprocess.Result
                    do {
                        guard !handle.isCancelled else {
                            continuation.resume(returning: RunnerResult(finalText: "", sessionId: sessionId, activities: [],
                                                                         errorKind: .cancelled, errorMessage: "已停止",
                                                                         durationSeconds: Date().timeIntervalSince(start)))
                            return
                        }
                        execution = try Subprocess.run(
                            executable: launchURL, arguments: launchArguments, directory: canonicalWorkingDir,
                            environment: environment, input: stdinPrompt,
                            isCancelled: { handle.isCancelled },
                            onTick: {
                                guard waitingForOpenCodeEvent, !handle.isCancelled else { return }
                                let now = ContinuousClock.now
                                if let deadline = firstEventDeadline {
                                    guard now >= deadline else { return }
                                    waitingForOpenCodeEvent = false
                                    onActivity(Self.openCodeFirstEventNotice)
                                } else {
                                    firstEventDeadline = now.advanced(by: self.openCodeFirstEventDelay)
                                }
                            },
                            stdout: { data in
                                stdoutLineBuffer.append(data)
                                for line in Self.drainLines(from: &stdoutLineBuffer, scanned: &stdoutScannedBytes) { consume(line) }
                            },
                            stderr: { data in
                                rawStderr.append(data)
                                if rawStderr.count > 64 * 1024 { rawStderr = Data(rawStderr.suffix(64 * 1024)) }
                                if agent.driver == .opencodeCLI {
                                    stderrSummary = Self.openCodeStderrSummary(rawStderr)
                                    handle.setStderrSummary(stderrSummary ?? "")
                                } else {
                                    handle.appendStderr(String(decoding: data, as: UTF8.self))
                                }
                            }
                        )
                        if !stdoutLineBuffer.isEmpty {
                            consume(String(decoding: stdoutLineBuffer, as: UTF8.self))
                        }
                    } catch {
                        let failure = Self.isArgumentTooLong(error)
                            ? "这条消息超出当前 CLI 的命令参数长度。请改用支持长消息的成员，或将长正文作为附件。"
                            : "启动或读取 CLI 失败：\(error.localizedDescription)"
                        continuation.resume(returning: RunnerResult(
                            finalText: parser.finalAccumulatedText(), sessionId: parser.capturedSessionId ?? sessionId,
                            activities: capturedActivities, errorKind: .generic,
                            errorMessage: failure, durationSeconds: Date().timeIntervalSince(start),
                            usage: parser.capturedUsage, thinkingText: parser.accumulatedThinkingText()
                        ))
                        return
                    }

                    var finalText = parser.finalAccumulatedText()
                    if let tmpURL = codexLastMsgURL {
                        if let saved = try? String(contentsOf: tmpURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
                           !saved.isEmpty {
                            finalText = saved
                        }
                    }

                    let elapsed = Date().timeIntervalSince(start)
                    let exitCode = execution.status
                    let resolvedModelId: String? = {
                        if let captured = parser.capturedModel, !captured.isEmpty {
                            return captured
                        }
                        if !trimmedModel.isEmpty {
                            return trimmedModel
                        }
                        let eff = ModelCatalogService.shared.effectiveModelId(for: agent).modelId
                        return eff.isEmpty ? nil : eff
                    }()
                    let resolvedEffort: String? = {
                        if !trimmedEffort.isEmpty { return trimmedEffort }
                        let eff = ModelCatalogService.shared.effectiveReasoningEffort(for: agent).level
                        return eff.isEmpty ? nil : eff
                    }()

                    let capturedUsage = parser.capturedUsage
                    let capturedThinking = parser.accumulatedThinkingText()

                    if handle.isCancelled {
                        let cancellation = handle.killedByWatchdog ? "已被定时监工切断" : "已手动停止"
                        continuation.resume(returning: RunnerResult(
                            finalText: finalText,
                            sessionId: parser.capturedSessionId ?? sessionId,
                            activities: capturedActivities,
                            errorKind: .cancelled,
                            errorMessage: [cancellation, stderrSummary].compactMap { $0 }.joined(separator: "。"),
                            durationSeconds: elapsed,
                            resolvedModel: resolvedModelId,
                            resolvedReasoningEffort: resolvedEffort,
                            usage: capturedUsage,
                            thinkingText: capturedThinking
                        ))
                        return
                    }

                    let trimmedFinal = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
                    let protocolComplete = agent.driver != .customCLI && parser.confirmedCompletion
                    let terminalMissing = agent.driver != .customCLI && !protocolComplete
                    let parserErr = parser.capturedError
                        ?? ((trimmedFinal.isEmpty || terminalMissing) ? parser.capturedToolError : nil)
                        ?? (terminalMissing ? "CLI 未返回本轮完成事件，已保留收到的内容。" : nil)
                    let fatalTruncation = execution.outputTruncated && !protocolComplete

                    if exitCode != 0 || parserErr != nil || fatalTruncation {
                        let combinedErr = [parserErr, fatalTruncation ? "子进程结束后输出流未正常关闭" : nil,
                                           String(decoding: rawStderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)]
                            .compactMap { $0 }
                            .filter { !$0.isEmpty }
                            .joined(separator: "\n")
                        let kind = Self.classifyError(combinedErr)
                        continuation.resume(returning: RunnerResult(
                            finalText: trimmedFinal,
                            sessionId: parser.capturedSessionId ?? sessionId,
                            activities: capturedActivities,
                            errorKind: kind,
                            errorMessage: Self.humanReadableError(kind: kind, raw: combinedErr, exitCode: exitCode,
                                                                  driver: exitCode != 0 ? agent.driver : nil),
                            durationSeconds: elapsed,
                            resolvedModel: resolvedModelId,
                            resolvedReasoningEffort: resolvedEffort,
                            usage: capturedUsage,
                            thinkingText: capturedThinking
                        ))
                        return
                    }

                    continuation.resume(returning: RunnerResult(
                        finalText: trimmedFinal,
                        sessionId: parser.capturedSessionId ?? sessionId,
                        activities: capturedActivities,
                        errorKind: .none,
                        errorMessage: nil,
                        durationSeconds: elapsed,
                        resolvedModel: resolvedModelId,
                        resolvedReasoningEffort: resolvedEffort,
                        usage: capturedUsage,
                        thinkingText: capturedThinking
                    ))
                }
            }
        } onCancel: {
            handle.cancel()
        }
    }

    // MARK: - OpenAI-Compatible Streaming API Driver

    private func runOpenAIAPI(
        agent: AgentConfig,
        prompt: String,
        handle: ActiveRunHandle,
        onStreamDelta: @escaping @Sendable (String) -> Void,
        onActivity: @escaping @Sendable (String) -> Void,
        onThinkingDelta: @escaping @Sendable (String) -> Void,
        onUsageUpdate: @escaping @Sendable (TokenUsageSnapshot) -> Void
    ) async -> RunnerResult {
        let start = Date()
        var base = agent.apiBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty { base = "https://api.openai.com/v1" }
        while base.hasSuffix("/") { base.removeLast() }
        let endpoint = base.hasSuffix("/chat/completions") ? base : "\(base)/chat/completions"

        guard let url = URL(string: endpoint), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), url.host != nil else {
            return missingBinaryResult("API Base URL 无效：\(endpoint)", start: start)
        }
        guard !agent.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return missingBinaryResult("请先在成员设置中填写 \(agent.name) 的 API Key。", start: start)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("Bearer \(agent.apiKey.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")

        let requestedModel = agent.modelId.isEmpty ? "gpt-4o-mini" : agent.modelId
        var payload: [String: Any] = [
            "model": requestedModel,
            "stream": true,
            "stream_options": ["include_usage": true],
            "messages": [
                ["role": "system", "content": PromptContextBuilder.staticMemberIdentity(for: agent)],
                ["role": "user", "content": prompt]
            ]
        ]

        guard let body = try? JSONSerialization.data(withJSONObject: payload) else {
            return missingBinaryResult("构建 API 请求失败。", start: start)
        }
        request.httpBody = body
        onActivity("正在连接 API...")

        var accumulated = ""
        var accumulatedThinking = ""
        var reportedModel: String?
        var apiUsage: TokenUsageSnapshot?
        var finished = false
        var receivedCompletionEvent = false
        var terminalIssue: String?

        func result(_ kind: RunnerErrorKind, _ message: String? = nil, activities: [ToolActivity] = []) -> RunnerResult {
            RunnerResult(
                finalText: (kind == .cancelled ? accumulated : accumulated.trimmingCharacters(in: .whitespacesAndNewlines)),
                sessionId: nil,
                activities: activities,
                errorKind: kind,
                errorMessage: message,
                durationSeconds: Date().timeIntervalSince(start),
                resolvedModel: reportedModel ?? requestedModel,
                usage: apiUsage,
                thinkingText: accumulatedThinking.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }

        func consume(_ json: [String: Any], nonStreaming: Bool) {
            if reportedModel == nil, let model = json["model"] as? String, !model.isEmpty {
                reportedModel = model
            }
            if let usage = json["usage"] as? [String: Any] {
                let input = (usage["prompt_tokens"] as? Int) ?? (usage["input_tokens"] as? Int) ?? 0
                let output = (usage["completion_tokens"] as? Int) ?? (usage["output_tokens"] as? Int) ?? 0
                let details = usage["prompt_tokens_details"] as? [String: Any]
                let cached = (details?["cached_tokens"] as? Int)
                    ?? (usage["prompt_cache_hit_tokens"] as? Int)
                    ?? (usage["cached_input_tokens"] as? Int)
                    ?? 0
                let completionDetails = usage["completion_tokens_details"] as? [String: Any]
                let snapshot = TokenUsageSnapshot(
                    inputTokens: max(input, cached),
                    outputTokens: output,
                    thinkingTokens: (completionDetails?["reasoning_tokens"] as? Int) ?? 0,
                    cacheReadTokens: cached,
                    cacheWriteTokens: 0,
                    totalTokens: (usage["total_tokens"] as? Int) ?? (input + output)
                )
                if snapshot.hasData {
                    apiUsage = snapshot
                    handle.recordProgress()
                    onUsageUpdate(snapshot)
                }
            }

            guard let choices = json["choices"] as? [[String: Any]], let choice = choices.first else { return }
            let message = choice[nonStreaming ? "message" : "delta"] as? [String: Any]
            if !nonStreaming {
                receivedCompletionEvent = true
            }
            if let reason = choice["finish_reason"] as? String, !reason.isEmpty {
                if !nonStreaming { finished = true }
                if ["length", "content_filter", "tool_calls", "function_call", "error"].contains(reason.lowercased()) {
                    terminalIssue = "API 提前结束本轮（\(reason)），已保留收到的内容。"
                }
            }
            guard let message else { return }
            if let reasoning = (message["reasoning_content"] as? String) ?? (message["reasoning"] as? String),
               !reasoning.isEmpty {
                accumulatedThinking += reasoning
                handle.recordProgress()
                onThinkingDelta(reasoning)
            }
            if let content = message["content"] as? String {
                if nonStreaming { finished = true }
                if !content.isEmpty {
                    accumulated += content
                    handle.appendOutput(content)
                    onStreamDelta(content)
                }
            }
        }

        func apiError(_ error: Any) -> RunnerResult {
            let message = (error as? [String: Any])?["message"] as? String ?? String(describing: error)
            let kind = Self.classifyError(message)
            return result(kind, Self.humanReadableError(kind: kind, raw: message, exitCode: 0))
        }

        func consumeJSONResponse(_ body: Data) -> RunnerResult? {
            guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
            if let error = json["error"] { return apiError(error) }
            consume(json, nonStreaming: true)
            return nil
        }

        let jsonBodyLimit = 8 * 1024 * 1024
        let oversizedJSONMessage = "API 返回的 JSON 超过 8 MB。"
        do {
            for attempt in 0...1 {
                try Task.checkCancellation()
                let (bytes, response) = try await apiSession.bytes(for: request)
                guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
                guard (200...299).contains(http.statusCode) else {
                    var errorBody = Data()
                    for try await byte in bytes {
                        errorBody.append(byte)
                        if errorBody.count == 4096 { break }
                    }
                    let message = String(decoding: errorBody, as: UTF8.self)
                    if attempt == 0, [400, 422].contains(http.statusCode),
                       message.localizedCaseInsensitiveContains("stream_options") {
                        payload.removeValue(forKey: "stream_options")
                        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
                        continue
                    }
                    let kind: RunnerErrorKind
                    switch http.statusCode {
                    case 429: kind = .rateLimited
                    case 401, 403: kind = .authExpired
                    default: kind = .generic
                    }
                    return result(
                        kind,
                        Self.humanReadableError(kind: kind, raw: message, exitCode: Int32(http.statusCode)),
                        activities: [ToolActivity(label: "HTTP \(http.statusCode)")]
                    )
                }

                let mediaType = http.mimeType?.lowercased() ?? ""
                if mediaType == "application/json" || mediaType.hasSuffix("+json") {
                    var body = Data()
                    for try await byte in bytes {
                        guard body.count < jsonBodyLimit else { return result(.network, oversizedJSONMessage) }
                        body.append(byte)
                    }
                    if handle.isCancelled || Task.isCancelled { return result(.cancelled, "已停止") }
                    if let error = consumeJSONResponse(body) { return error }
                    break
                }

                // Some compatible gateways label a JSON response as SSE, or omit Content-Type.
                // A JSON object starts with "{", whereas a streaming response starts with an SSE field.
                var firstNonemptyLine = true
                var jsonBody: Data?
                for try await line in bytes.lines {
                    if handle.isCancelled || Task.isCancelled { return result(.cancelled, "已停止") }
                    if firstNonemptyLine {
                        let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
                        if trimmedLine.isEmpty { continue }
                        firstNonemptyLine = false
                        if trimmedLine.hasPrefix("{") { jsonBody = Data() }
                    }
                    if let size = jsonBody?.count {
                        guard size + line.utf8.count < jsonBodyLimit else {
                            return result(.network, oversizedJSONMessage)
                        }
                        jsonBody?.append(contentsOf: line.utf8)
                        jsonBody?.append(0x0A)
                        continue
                    }
                    guard line.hasPrefix("data:") else { continue }
                    let event = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                    if event == "[DONE]" {
                        finished = receivedCompletionEvent
                        break
                    }
                    guard let json = try? JSONSerialization.jsonObject(with: Data(event.utf8)) as? [String: Any] else { continue }
                    if let error = json["error"] { return apiError(error) }
                    consume(json, nonStreaming: false)
                }
                if let jsonBody, let error = consumeJSONResponse(jsonBody) { return error }
                break
            }

            if handle.isCancelled || Task.isCancelled { return result(.cancelled, "已停止") }
            if let terminalIssue { return result(.generic, terminalIssue) }
            return finished ? result(.none) : result(.network, "API 未返回有效的本轮完成事件，已保留收到的内容。")
        } catch {
            if handle.isCancelled || Task.isCancelled { return result(.cancelled, "已停止") }
            return result(.network, "网络连接失败：\(error.localizedDescription)")
        }
    }

    // MARK: - Helpers

    private static func isArgumentTooLong(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(E2BIG) { return true }
        guard let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error else { return false }
        return isArgumentTooLong(underlying)
    }

    static func openCodePermissionEnvironmentValue(
        mode: ExecutionPermissionMode,
        workingDirectory: URL,
        existingValue: String? = nil
    ) -> String? {
        OpenCodeHeadlessPermission.environmentValue(mode: mode, workingDirectory: workingDirectory,
                                                   existingValue: existingValue)
    }

    static let openCodeFirstEventNotice = "等待 OpenCode 首个事件（若持续无响应请检查权限或重试）"

    private static func openCodeStderrSummary(_ tail: Data) -> String? {
        let text = String(decoding: tail.suffix(2_000), as: UTF8.self).lowercased()
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let category: String
        if text.contains("permission") || text.contains("access denied") {
            category = "权限"
        } else {
            switch classifyError(text) {
            case .authExpired: category = "鉴权"
            case .rateLimited: category = "限流"
            case .network: category = "连接"
            default: category = "其他"
            }
        }
        return "OpenCode 标准错误末尾有输出（\(category)类）"
    }

    private func missingBinaryResult(_ message: String, start: Date) -> RunnerResult {
        RunnerResult(
            finalText: "",
            sessionId: nil,
            activities: [],
            errorKind: .generic,
            errorMessage: message,
            durationSeconds: Date().timeIntervalSince(start)
        )
    }

    private static let customPromptVariable = "CRACKCREW_PROMPT"

    /// Keeps the prompt in the environment, outside the shell source, and adapts quoting at each placeholder.
    static func expandCustomCLITemplate(_ template: String) -> String {
        let placeholder = "{{prompt}}"
        let expansion = "${\(customPromptVariable)}"
        var result = ""
        var quote: Character?
        var index = template.startIndex

        while index < template.endIndex {
            let character = template[index]
            if character == "\\", quote != "'" {
                result.append(character)
                template.formIndex(after: &index)
                if index < template.endIndex {
                    result.append(template[index])
                    template.formIndex(after: &index)
                }
                continue
            }
            if character == "'" || character == "\"" {
                if quote == character {
                    quote = nil
                } else if quote == nil {
                    quote = character
                }
            }
            if template[index...].hasPrefix(placeholder) {
                switch quote {
                case "'": result += "'\"\(expansion)\"'"
                case "\"": result += expansion
                default: result += "\"\(expansion)\""
                }
                template.formIndex(&index, offsetBy: placeholder.count)
            } else {
                result.append(character)
                template.formIndex(after: &index)
            }
        }
        return result
    }

    /// Splits complete lines off `buffer`. `scanned` remembers how many pending bytes are already known to
    /// contain no newline, so a huge single line (large tool output) is scanned once instead of once per chunk.
    static func drainLines(from buffer: inout Data, scanned: inout Int) -> [String] {
        var result: [String] = []
        var consumed = 0
        buffer.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            var cursor = max(0, min(scanned, raw.count))
            while cursor < raw.count, let hit = memchr(base + cursor, 0x0A, raw.count - cursor) {
                let end = base.distance(to: hit)
                let line = String(decoding: UnsafeRawBufferPointer(rebasing: raw[consumed..<end]), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !line.isEmpty { result.append(line) }
                consumed = end + 1
                cursor = consumed
            }
        }
        if consumed > 0 { buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + consumed)) }
        scanned = buffer.count
        return result
    }

    static func classifyError(_ raw: String) -> RunnerErrorKind {
        let lower = raw.lowercased()
        if lower.contains("429") || lower.contains("rate limit") || lower.contains("too many requests") || lower.contains("quota") || lower.contains("exhausted") {
            return .rateLimited
        }
        if lower.range(of: #"\b(?:401|403|unauthori[sz]ed|not logged in|invalid api key|authentication|expired token|token (?:has )?expired|invalid (?:access )?token|login required|please (?:log|sign) in)\b"#,
                       options: .regularExpression) != nil {
            return .authExpired
        }
        if lower.contains("could not resolve") || lower.contains("econnrefused") || lower.contains("timed out") || lower.contains("network") || lower.contains("connection reset") {
            return .network
        }
        return .generic
    }

    static func humanReadableError(kind: RunnerErrorKind, raw: String, exitCode: Int32, driver: DriverType? = nil) -> String {
        let snippet = String(raw.prefix(280))
        switch kind {
        case .rateLimited:
            return "触发频率限制或额度暂满（不会盲目重跑，建议稍候或切换其他同事）。\n详情：\(snippet)"
        case .authExpired:
            let hint: String
            switch driver {
            case .agyCLI: hint = "请在终端运行 `agy`，按交互提示登录。"
            case .codexCLI: hint = "请在终端运行 `codex login` 后重试。"
            case .opencodeCLI: hint = "请在终端运行 `opencode auth login`，重新登录对应的供应商。"
            default: hint = "请在终端重新登录或更新 API Key。"
            }
            return "登录失效或未获得授权。\(hint)\n详情：\(snippet)"
        case .network:
            return "网络连接异常，请检查网络或代理设置。\n详情：\(snippet)"
        case .cancelled:
            return "已停止"
        case .generic, .none:
            return snippet.isEmpty ? "CLI 异常退出（退出码 \(exitCode)）" : "执行出错（退出码 \(exitCode)）：\(snippet)"
        }
    }
}
