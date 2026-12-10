import Foundation
import Synchronization

/// Live handle for an active CLI or API run, exposing kill control and rolling telemetry for Watchdog.
final class ActiveRunHandle: Sendable {
    let agentId: String
    let roomId: UUID
    let startedAt: Date = Date()

    private struct State: Sendable {
        var process: Process?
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

    func attach(process: Process) {
        let cancelled = state.withLock {
            $0.process = process
            return $0.isCancelled
        }
        if cancelled { terminateProcess(process) }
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
        let work: (Process?, (@Sendable () -> Void)?)? = state.withLock { value in
            guard !value.isCancelled, expectedProgress.map({ $0 == value.progressGeneration }) ?? true else {
                return nil
            }
            value.isCancelled = true
            value.killedByWatchdog = byWatchdog
            return (value.process, value.cancelNetwork)
        }
        guard let (process, stopNetwork) = work else { return false }
        stopNetwork?()
        if let process { terminateProcess(process) }
        return true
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

    private func terminateProcess(_ proc: Process) {
        Subprocess.signal(proc, SIGTERM)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.2) {
            Subprocess.signal(proc, SIGKILL)
        }
    }
}

/// Executes agy, codex, opencode, custom CLI, and OpenAI-compatible API calls with live streaming.
final class CLIRunner: Sendable {
    static let shared = CLIRunner()

    private init() {}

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
                return missingBinaryResult("自定义 CLI 无法通过命令参数接收包含 NUL 的消息。请改用支持标准输入的成员。", start: start)
            }
            let escaped = prompt.replacingOccurrences(of: "'", with: "'\\''")
            let cmd = template.replacingOccurrences(of: "{{prompt}}", with: "'\(escaped)'")
            // Use non-login -c so user ~/.zprofile `cd` statements never hijack canonicalWorkingDir
            arguments = ["-c", cmd]

        case .openAIAPI:
            return missingBinaryResult("内部驱动路由错误。", start: start)
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async { [arguments, stdinPrompt, codexLastMsgURL] in
                    defer {
                        if let codexLastMsgURL { try? FileManager.default.removeItem(at: codexLastMsgURL) }
                    }
                    let environment = EnvironmentResolver.shared.resolvedEnvironment()
                    var launchURL = URL(fileURLWithPath: executablePath)
                    var launchArguments = arguments
                    if agent.driver == .opencodeCLI,
                       effectiveMode == .safe || environment["CRACKCREW_OPENCODE_PLUGINS"] != "1" {
                        launchArguments.insert("--pure", at: 1)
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
                    func consume(_ line: String) {
                        let parsed = parser.consume(line: line)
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
                            onLaunch: { handle.attach(process: $0) },
                            stdout: { data in
                                stdoutLineBuffer.append(data)
                                for line in Self.drainLines(from: &stdoutLineBuffer) { consume(line) }
                            },
                            stderr: { data in
                                rawStderr.append(data)
                                if rawStderr.count > 64 * 1024 { rawStderr = Data(rawStderr.suffix(64 * 1024)) }
                                handle.appendStderr(String(decoding: data, as: UTF8.self))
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
                        continuation.resume(returning: RunnerResult(
                            finalText: finalText,
                            sessionId: parser.capturedSessionId ?? sessionId,
                            activities: capturedActivities,
                            errorKind: .cancelled,
                            errorMessage: handle.killedByWatchdog ? "已被定时监工切断" : "已手动停止",
                            durationSeconds: elapsed,
                            resolvedModel: resolvedModelId,
                            resolvedReasoningEffort: resolvedEffort,
                            usage: capturedUsage,
                            thinkingText: capturedThinking
                        ))
                        return
                    }

                    let trimmedFinal = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
                    let terminalMissing = agent.driver != .customCLI && !parser.confirmedCompletion
                    let parserErr = parser.capturedError
                        ?? ((trimmedFinal.isEmpty || terminalMissing) ? parser.capturedToolError : nil)
                        ?? (terminalMissing ? "CLI 未返回本轮完成事件，已保留收到的内容。" : nil)

                    if exitCode != 0 || parserErr != nil || execution.outputTruncated {
                        let combinedErr = [parserErr, execution.outputTruncated ? "子进程结束后输出流未正常关闭" : nil,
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
                            errorMessage: Self.humanReadableError(kind: kind, raw: combinedErr, exitCode: exitCode),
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
        request.setValue("Bearer \(agent.apiKey.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")

        let requestedModel = agent.modelId.isEmpty ? "gpt-4o-mini" : agent.modelId
        let payload: [String: Any] = [
            "model": requestedModel,
            "stream": true,
            "stream_options": ["include_usage": true],
            "messages": [
                ["role": "system", "content": "你是 CrackCrew 协作群中的成员 \(agent.name)（@\(agent.handle)）。请用简洁自然的中文回答；只有在明确需要其他同事接手时，才在回复最后一行写 [[NEXT: @handle | 任务说明]]。"],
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
        var reportedModel: String? = nil
        var apiUsage: TokenUsageSnapshot? = nil
        var finished = false
        var receivedCompletionEvent = false
        var terminalIssue: String?
        do {
            let (bytes, response) = try await URLSession.shared.bytes(for: request)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                var errBody = ""
                for try await line in bytes.lines {
                    errBody += line
                    if errBody.utf8.count >= 4096 { break }
                }
                let kind: RunnerErrorKind = http.statusCode == 429 ? .rateLimited : (http.statusCode == 401 || http.statusCode == 403 ? .authExpired : .generic)
                return RunnerResult(
                    finalText: "",
                    sessionId: nil,
                    activities: [ToolActivity(label: "HTTP \(http.statusCode)")],
                    errorKind: kind,
                    errorMessage: Self.humanReadableError(kind: kind, raw: errBody, exitCode: Int32(http.statusCode)),
                    durationSeconds: Date().timeIntervalSince(start),
                    resolvedModel: requestedModel
                )
            }

            for try await line in bytes.lines {
                if handle.isCancelled {
                    return RunnerResult(
                        finalText: accumulated,
                        sessionId: nil,
                        activities: [],
                        errorKind: .cancelled,
                        errorMessage: "已停止",
                        durationSeconds: Date().timeIntervalSince(start),
                        resolvedModel: reportedModel ?? requestedModel,
                        usage: apiUsage,
                        thinkingText: accumulatedThinking.trimmingCharacters(in: .whitespacesAndNewlines)
                    )
                }
                guard line.hasPrefix("data:") else { continue }
                let payloadStr = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if payloadStr == "[DONE]" {
                    finished = receivedCompletionEvent
                    break
                }
                guard let data = payloadStr.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                if let error = json["error"] {
                    let message = (error as? [String: Any])?["message"] as? String ?? String(describing: error)
                    let kind = Self.classifyError(message)
                    return RunnerResult(finalText: accumulated, sessionId: nil, activities: [], errorKind: kind,
                                        errorMessage: Self.humanReadableError(kind: kind, raw: message, exitCode: 0),
                                        durationSeconds: Date().timeIntervalSince(start), resolvedModel: reportedModel ?? requestedModel,
                                        usage: apiUsage, thinkingText: accumulatedThinking.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                if let choices = json["choices"] as? [[String: Any]], let choice = choices.first {
                    receivedCompletionEvent = true
                    if let reason = choice["finish_reason"] as? String, !reason.isEmpty {
                        finished = true
                        if ["length", "content_filter", "tool_calls", "function_call", "error"].contains(reason.lowercased()) {
                            terminalIssue = "API 提前结束本轮（\(reason)），已保留收到的内容。"
                        }
                    }
                }
                if reportedModel == nil, let m = json["model"] as? String, !m.isEmpty {
                    reportedModel = m
                }
                if let u = json["usage"] as? [String: Any] {
                    let inp = (u["prompt_tokens"] as? Int) ?? (u["input_tokens"] as? Int) ?? 0
                    let out = (u["completion_tokens"] as? Int) ?? (u["output_tokens"] as? Int) ?? 0
                    let tot = (u["total_tokens"] as? Int) ?? (inp + out)
                    let details = u["prompt_tokens_details"] as? [String: Any]
                    let cached = (details?["cached_tokens"] as? Int)
                        ?? (u["prompt_cache_hit_tokens"] as? Int)
                        ?? (u["cached_input_tokens"] as? Int)
                        ?? 0
                    let compDetails = u["completion_tokens_details"] as? [String: Any]
                    let think = (compDetails?["reasoning_tokens"] as? Int) ?? 0
                    let snap = TokenUsageSnapshot(
                        inputTokens: max(inp, cached),
                        outputTokens: out,
                        thinkingTokens: think,
                        cacheReadTokens: cached,
                        cacheWriteTokens: 0,
                        totalTokens: tot
                    )
                    if snap.hasData {
                        apiUsage = snap
                        handle.recordProgress()
                        onUsageUpdate(snap)
                    }
                }
                guard let choices = json["choices"] as? [[String: Any]],
                      let delta = choices.first?["delta"] as? [String: Any] else { continue }
                if let reasoning = (delta["reasoning_content"] as? String) ?? (delta["reasoning"] as? String),
                   !reasoning.isEmpty {
                    accumulatedThinking += reasoning
                    handle.recordProgress()
                    onThinkingDelta(reasoning)
                }
                if let content = delta["content"] as? String, !content.isEmpty {
                    accumulated += content
                    handle.appendOutput(content)
                    onStreamDelta(content)
                }
            }

            return RunnerResult(
                finalText: accumulated.trimmingCharacters(in: .whitespacesAndNewlines),
                sessionId: nil,
                activities: [],
                errorKind: terminalIssue != nil ? .generic : (finished ? .none : .network),
                errorMessage: terminalIssue ?? (finished ? nil : "API 未返回有效的本轮完成事件，已保留收到的内容。"),
                durationSeconds: Date().timeIntervalSince(start),
                resolvedModel: reportedModel ?? requestedModel,
                usage: apiUsage,
                thinkingText: accumulatedThinking.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        } catch {
            let kind: RunnerErrorKind = (handle.isCancelled || Task.isCancelled) ? .cancelled : .network
            return RunnerResult(
                finalText: accumulated,
                sessionId: nil,
                activities: [],
                errorKind: kind,
                errorMessage: kind == .cancelled ? "已停止" : "网络连接失败：\(error.localizedDescription)",
                durationSeconds: Date().timeIntervalSince(start),
                resolvedModel: reportedModel ?? requestedModel, usage: apiUsage,
                thinkingText: accumulatedThinking.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
    }

    // MARK: - Helpers

    private static func isArgumentTooLong(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(E2BIG) { return true }
        guard let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error else { return false }
        return isArgumentTooLong(underlying)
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

    private static func drainLines(from buffer: inout Data) -> [String] {
        var result: [String] = []
        let newline = UInt8(ascii: "\n")
        var start = buffer.startIndex
        for end in buffer.indices where buffer[end] == newline {
            let line = String(decoding: buffer[start..<end], as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !line.isEmpty { result.append(line) }
            start = buffer.index(after: end)
        }
        buffer.removeSubrange(buffer.startIndex..<start)
        return result
    }

    static func classifyError(_ raw: String) -> RunnerErrorKind {
        let lower = raw.lowercased()
        if lower.contains("429") || lower.contains("rate limit") || lower.contains("too many requests") || lower.contains("quota") || lower.contains("exhausted") {
            return .rateLimited
        }
        if lower.contains("401") || lower.contains("403") || lower.contains("unauthorized") || lower.contains("not logged in") || lower.contains("invalid api key") || lower.contains("authentication") {
            return .authExpired
        }
        if lower.contains("could not resolve") || lower.contains("econnrefused") || lower.contains("timed out") || lower.contains("network") || lower.contains("connection reset") {
            return .network
        }
        return .generic
    }

    static func humanReadableError(kind: RunnerErrorKind, raw: String, exitCode: Int32) -> String {
        let snippet = String(raw.prefix(280))
        switch kind {
        case .rateLimited:
            return "触发频率限制或额度暂满（不会盲目重跑，建议稍候或切换其他同事）。\n详情：\(snippet)"
        case .authExpired:
            return "登录态已过期或 API Key 无效，请在终端重新登录或更新 Key。\n详情：\(snippet)"
        case .network:
            return "网络连接异常，请检查网络或代理设置。\n详情：\(snippet)"
        case .cancelled:
            return "已停止"
        case .generic, .none:
            return snippet.isEmpty ? "CLI 异常退出（退出码 \(exitCode)）" : "执行出错（退出码 \(exitCode)）：\(snippet)"
        }
    }
}

// MARK: - Unified NDJSON Stream Parser (Verified for agy 1.5.26, codex 0.174.0, opencode 1.19.6)

private final class StreamEventParser {
    let driver: DriverType
    private let lock = NSLock()
    private var accumulatedText = ""
    private var accumulatedThinking = ""
    private var lastFullMessage = ""
    private var seenActivityKeys: Set<String> = []
    private var seenReasoningPartLengths: [String: Int] = [:]
    private var _capturedSessionId: String?
    private var _capturedError: String?
    private var _capturedToolError: String?
    private var _capturedModel: String?
    private var _capturedUsage: TokenUsageSnapshot?
    private var _agyAccumulatedUsage = TokenUsageSnapshot()
    private var _openCodeAccumulatedUsage = TokenUsageSnapshot()
    private var _openCodeCurrentStepText = ""
    private var _openCodeFinalStopText = ""
    private var _confirmedCompletion = false

    var confirmedCompletion: Bool { lock.withLock { _confirmedCompletion } }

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

    func accumulatedThinkingText() -> String {
        lock.lock()
        defer { lock.unlock() }
        return accumulatedThinking.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    init(driver: DriverType) {
        self.driver = driver
    }

    func consume(line: String) -> (textDelta: String?, thinkingDelta: String?, activity: String?, usageUpdated: Bool) {
        lock.lock()
        defer { lock.unlock() }

        guard line.first == "{",
              let data = line.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            if driver == .customCLI {
                let chunk = accumulatedText.isEmpty ? line : "\n\(line)"
                accumulatedText += chunk
                return (chunk, nil, nil, false)
            }
            return (nil, nil, nil, false)
        }

        // Capture session / conversation / thread ID, actual runtime model & exact token/cache telemetry
        captureSessionId(from: json)
        captureRuntimeModel(from: json)
        let usageUpdated = captureTokenUsage(from: json)

        let res: (textDelta: String?, thinkingDelta: String?, activity: String?)
        switch driver {
        case .agyCLI:
            res = consumeAgyEvent(json)
        case .codexCLI:
            res = consumeCodexEvent(json)
        case .opencodeCLI:
            res = consumeOpenCodeEvent(json)
        case .customCLI, .openAIAPI:
            let g = consumeGenericEvent(json)
            res = (g.textDelta, nil, g.activity)
        }
        return (res.textDelta, res.thinkingDelta, res.activity, usageUpdated)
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

    // MARK: - 1. Antigravity CLI (`agy 1.5.26` --output-format stream-json)

    private func consumeAgyEvent(_ json: [String: Any]) -> (textDelta: String?, thinkingDelta: String?, activity: String?) {
        let agyEvent = (json["event"] as? String ?? "").lowercased()

        if agyEvent == "step_update", let step = json["step_update"] as? [String: Any] {
            if let cid = step["conversation_id"] as? String, !cid.isEmpty {
                _capturedSessionId = cid
            }
            let stepType = (step["step_type"] as? String ?? "").lowercased()
            let state = (step["state"] as? String ?? "").uppercased()

            if stepType == "thinking" || stepType == "thought" || stepType == "reasoning" {
                if let delta = (step["thinking_delta"] as? String) ?? (step["thought_delta"] as? String) ?? (step["text_delta"] as? String),
                   !delta.isEmpty {
                    accumulatedThinking += delta
                    return (nil, delta, nil)
                }
                return (nil, nil, nil)
            }

            if stepType == "agent_response" {
                if let tDelta = (step["thinking_delta"] as? String) ?? (step["thought_delta"] as? String), !tDelta.isEmpty {
                    accumulatedThinking += tDelta
                    return (nil, tDelta, nil)
                }
                if let delta = step["text_delta"] as? String, !delta.isEmpty {
                    accumulatedText += delta
                    return (delta, nil, nil)
                }
                return (nil, nil, nil)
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

                    if let params = toolInfo?["parameters"] as? [String: Any] {
                        if let cmd = (params["CommandLine"] as? String) ?? (params["command"] as? String), !cmd.isEmpty {
                            return (nil, nil, "执行：\(compactCommand(cmd))")
                        }
                        if let path = (params["Path"] as? String) ?? (params["TargetFile"] as? String) ?? (params["AbsolutePath"] as? String), !path.isEmpty {
                            let base = (path as NSString).lastPathComponent
                            return (nil, nil, "\(friendlyToolVerb(toolName)) \(base)")
                        }
                    }
                    return (nil, nil, "调用 \(toolName)")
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
            if accumulatedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               !response.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                accumulatedText = response
                return (response, nil, nil)
            }
            return (nil, nil, nil)
        }

        if agyEvent == "error" {
            _capturedError = (json["error"] as? String) ?? (json["message"] as? String) ?? "agy 报告本轮失败。"
            return (nil, nil, nil)
        }

        let g = consumeGenericEvent(json)
        return (g.textDelta, nil, g.activity)
    }

    // MARK: - 2. Codex CLI (`codex-cli 0.174.0` exec --json)

    private func consumeCodexEvent(_ json: [String: Any]) -> (textDelta: String?, thinkingDelta: String?, activity: String?) {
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
            _capturedError = msg ?? "Codex 报告本轮失败。"
            return (nil, nil, nil)
        }

        guard let item = json["item"] as? [String: Any] else {
            return (nil, nil, nil)
        }

        let itemType = (item["type"] as? String ?? "").lowercased()
        let itemId = (item["id"] as? String) ?? ""

        if itemType == "agent_message" || itemType == "message" {
            if let text = item["text"] as? String, !text.isEmpty {
                return (computeDelta(newText: text), nil, nil)
            }
            if let contentArr = item["content"] as? [[String: Any]] {
                let joined = contentArr.compactMap { $0["text"] as? String }.joined()
                if !joined.isEmpty {
                    return (computeDelta(newText: joined), nil, nil)
                }
            }
            return (nil, nil, nil)
        }

        // Deduplicate started/completed activity items by item.id
        let dedupeKey = itemId.isEmpty ? "codex-\(itemType)-\(eventType)" : "codex-\(itemId)"
        if itemType == "command_execution" {
            let status = (item["status"] as? String ?? "").lowercased()
            let exitCode = item["exit_code"] as? Int
            if status == "failed" || (exitCode != nil && exitCode != 0) {
                let cmd = (item["command"] as? String) ?? "终端命令"
                let errOut = (item["aggregated_output"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                _capturedToolError = "命令执行失败（\(compactCommand(cmd))）：\(errOut.isEmpty ? "退出码 \(exitCode ?? -1)" : String(errOut.prefix(180)))"
            }
            guard eventType == "item.started" || !seenActivityKeys.contains(dedupeKey) else { return (nil, nil, nil) }
            guard !seenActivityKeys.contains(dedupeKey) else { return (nil, nil, nil) }
            seenActivityKeys.insert(dedupeKey)
            let cmd = (item["command"] as? String) ?? "终端命令"
            return (nil, nil, "执行：\(compactCommand(cmd))")
        }

        if itemType == "file_change" {
            guard !seenActivityKeys.contains(dedupeKey) else { return (nil, nil, nil) }
            seenActivityKeys.insert(dedupeKey)
            return (nil, nil, "更新了工作区文件")
        }

        if itemType == "reasoning" {
            let key = itemId.isEmpty ? "codex-reasoning-\(seenReasoningPartLengths.count)" : "codex-reasoning-\(itemId)"
            if let text = item["text"] as? String, !text.isEmpty {
                let delta = appendReasoningChunk(partKey: key, fullText: text)
                return (nil, delta, nil)
            }
            return (nil, nil, nil)
        }

        return (nil, nil, nil)
    }

    // MARK: - 3. OpenCode CLI (`opencode 1.19.6` run --format json --thinking)

    private func consumeOpenCodeEvent(_ json: [String: Any]) -> (textDelta: String?, thinkingDelta: String?, activity: String?) {
        let eventType = (json["type"] as? String ?? "").lowercased()

        if eventType == "step_start" {
            _confirmedCompletion = false
            _openCodeCurrentStepText = ""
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
            // If reason == "tool-calls", any short English narration emitted before calling tools
            // stays out of `_openCodeFinalStopText` so the final bubble contains ONLY the clean final answer!
            _openCodeCurrentStepText = ""
            return (nil, nil, nil)
        }

        if eventType == "error" {
            _capturedError = (json["error"] as? String) ?? ((json["error"] as? [String: Any])?["message"] as? String)
                ?? (json["message"] as? String) ?? "OpenCode 报告本轮失败。"
            return (nil, nil, nil)
        }

        if let part = json["part"] as? [String: Any] {
            let partType = (part["type"] as? String ?? eventType).lowercased()
            if partType == "reasoning" || eventType == "reasoning",
               let text = part["text"] as? String, !text.isEmpty {
                let partId = (part["id"] as? String) ?? "oc-reasoning-\(seenReasoningPartLengths.count)"
                let delta = appendReasoningChunk(partKey: partId, fullText: text)
                return (nil, delta, nil)
            }
            if partType == "text", let text = part["text"] as? String, !text.isEmpty {
                _openCodeCurrentStepText = text
                // Only stream non-English-narration text live, or stream normally and let finalAccumulatedText replace with clean stop text
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                let looksLikeEnglishToolNarration = trimmed.count < 260
                    && (trimmed.hasPrefix("I'll ") || trimmed.hasPrefix("Let me ") || trimmed.hasPrefix("Now I'll ") || trimmed.hasPrefix("I have the full picture") || trimmed.hasPrefix("Skills reviewed"))
                if looksLikeEnglishToolNarration {
                    return (nil, nil, "正在检索工作区与技能…")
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
                let title = (state?["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let label: String
                if let title, !title.isEmpty {
                    label = "调用 \(toolName) · \(String(title.prefix(36)))"
                } else {
                    label = "调用 \(toolName)"
                }
                return (nil, nil, label)
            }
        }

        if let text = json["text"] as? String, !text.isEmpty {
            return (computeDelta(newText: text), nil, nil)
        }

        return (nil, nil, nil)
    }

    private func appendReasoningChunk(partKey: String, fullText: String) -> String? {
        let prevLen = seenReasoningPartLengths[partKey] ?? 0
        guard fullText.count > prevLen else { return nil }
        let suffix = String(fullText.dropFirst(prevLen))
        seenReasoningPartLengths[partKey] = fullText.count
        let prefix = (prevLen == 0 && !accumulatedThinking.isEmpty && !accumulatedThinking.hasSuffix("\n")) ? "\n" : ""
        let chunk = prefix + suffix
        accumulatedThinking += chunk
        return chunk
    }

    // MARK: - Generic Fallback

    private func consumeGenericEvent(_ json: [String: Any]) -> (textDelta: String?, activity: String?) {
        let eventType = (json["type"] as? String ?? "").lowercased()

        if let deltaObj = json["delta"] as? [String: Any], let text = deltaObj["text"] as? String, !text.isEmpty {
            accumulatedText += text
            return (text, nil)
        }
        if let deltaStr = json["delta"] as? String, !deltaStr.isEmpty {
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
                            toolLabel = "调用 \(n)"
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

    private func compactCommand(_ raw: String) -> String {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["/bin/zsh -lc ", "/bin/bash -lc ", "/bin/sh -c "] {
            if cleaned.hasPrefix(prefix) {
                cleaned = String(cleaned.dropFirst(prefix.count))
                if cleaned.hasPrefix("'") && cleaned.hasSuffix("'") && cleaned.count >= 2 {
                    cleaned = String(cleaned.dropFirst().dropLast())
                }
                break
            }
        }
        cleaned = cleaned.replacingOccurrences(of: "\n", with: " ")
        return String(cleaned.prefix(46))
    }

    private func friendlyToolVerb(_ toolName: String) -> String {
        let lower = toolName.lowercased()
        if lower.contains("read") || lower.contains("view") { return "读取" }
        if lower.contains("write") || lower.contains("edit") || lower.contains("replace") { return "编辑" }
        if lower.contains("grep") || lower.contains("find") || lower.contains("search") { return "搜索" }
        return "调用 \(toolName)"
    }

    private func computeDelta(newText: String) -> String? {
        if newText.hasPrefix(lastFullMessage) && !lastFullMessage.isEmpty {
            let delta = String(newText.dropFirst(lastFullMessage.count))
            lastFullMessage = newText
            accumulatedText += delta
            return delta.isEmpty ? nil : delta
        }
        if newText == lastFullMessage {
            return nil
        }
        if accumulatedText.isEmpty {
            lastFullMessage = newText
            accumulatedText = newText
            return newText
        }
        let sep = accumulatedText.hasSuffix("\n") ? "\n" : "\n\n"
        lastFullMessage = newText
        accumulatedText += sep + newText
        return sep + newText
    }
}
