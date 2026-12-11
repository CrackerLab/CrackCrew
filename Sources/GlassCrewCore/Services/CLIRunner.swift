import Darwin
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

    init() {}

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
                        if let permissionJSON = Self.openCodePermissionEnvironmentValue(
                            mode: effectiveMode,
                            workingDirectory: workingDirectory,
                            existingValue: environment["OPENCODE_PERMISSION"]
                        ) {
                            environment["OPENCODE_PERMISSION"] = permissionJSON
                        }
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
                                for line in Self.drainLines(from: &stdoutLineBuffer, scanned: &stdoutScannedBytes) { consume(line) }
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

    static func openCodePermissionEnvironmentValue(
        mode: ExecutionPermissionMode,
        workingDirectory: URL,
        existingValue: String? = nil
    ) -> String? {
        let roots = openCodeReferenceRoots(for: workingDirectory)
        var config: [String: Any] = [:]
        if let existingValue,
           let data = existingValue.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            config = parsed
        }

        if mode == .turbo {
            if config["external_directory"] == nil {
                config["external_directory"] = "allow"
            } else if let action = config["external_directory"] as? String, action.lowercased() == "ask" {
                config["external_directory"] = "allow"
            } else if var rules = config["external_directory"] as? [String: Any] {
                if rules["*"] == nil {
                    rules["*"] = "allow"
                }
                config["external_directory"] = rules
            }
        } else {
            guard !roots.isEmpty else { return existingValue }
            let patterns = roots.flatMap { root -> [String] in
                let trimmed = root == "/" ? "" : root.replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
                return ["\(trimmed)/*", "\(trimmed)/**"]
            }
            if config["external_directory"] == nil {
                var rules: [String: String] = [:]
                for pattern in patterns { rules[pattern] = "allow" }
                config["external_directory"] = rules
            } else if let action = config["external_directory"] as? String, action.lowercased() == "ask" {
                var rules: [String: String] = ["*": "ask"]
                for pattern in patterns { rules[pattern] = "allow" }
                config["external_directory"] = rules
            } else if var rules = config["external_directory"] as? [String: Any] {
                for pattern in patterns where rules[pattern] == nil {
                    rules[pattern] = "allow"
                }
                config["external_directory"] = rules
            } else {
                return existingValue
            }
        }

        guard let encoded = try? JSONSerialization.data(
            withJSONObject: config,
            options: [.sortedKeys, .withoutEscapingSlashes]
        ) else {
            return existingValue
        }
        return String(data: encoded, encoding: .utf8)
    }

    private static func openCodeReferenceRoots(for workingDirectory: URL) -> [String] {
        let standardized = workingDirectory.standardizedFileURL
        let canonical = standardized.resolvingSymlinksInPath()
        var roots: Set<String> = []
        for dir in [canonical, standardized] {
            let parent = dir.deletingLastPathComponent()
            if parent.lastPathComponent == "Tasks" {
                let root = parent.deletingLastPathComponent().path
                if !root.isEmpty && root != "/" {
                    roots.insert(root)
                }
            }
        }
        return roots.sorted()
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
