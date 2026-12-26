import Foundation
import Synchronization
import Testing
@testable import GlassCrewCore

private struct CodexFixture {
    let root: URL
    var old: URL { root.appendingPathComponent("older") }
    var new: URL { root.appendingPathComponent("newer") }

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("cc-runtime-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try install(old, "0.174.0")
        try install(new, "0.177.1")
        try setDefault("gpt-6.3-astra")
    }

    func setDefault(_ id: String) throws {
        try Data("model = '\(id)' # selected\n[other]\nmodel = \"ignored\"\n".utf8)
            .write(to: root.appendingPathComponent("config.toml"), options: .atomic)
    }

    func install(_ path: URL, _ version: String, reject: Bool = false) throws {
        let script = #"""
        #!/bin/sh
        if [ "$1" = "--version" ]; then
          echo "codex-cli \#(version)"
          exit 0
        fi
        echo "\#(path.lastPathComponent) $*" >> calls
        /bin/cat >/dev/null
        \#(reject ? "echo \"The 'gpt-6.3-astra' model is not supported when using Codex with a ChatGPT account.\" >&2; exit 1" : "")
        printf '%s\n' '{"type":"item.completed","item":{"id":"1","type":"agent_message","text":"ok"}}' '{"type":"turn.completed"}'
        """#
        try Data(script.utf8).write(to: path, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions:0o700], ofItemAtPath: path.path)
    }

    /// Change only the local version probe. An actual synthetic exec still
    /// goes through the normal fixture's call log and response.
    func replaceProbe(at file: URL, with body: String) throws {
        let original = try String(contentsOf: file, encoding: .utf8)
        let old = try #require(original.range(of: "if [ \"$1\" = \"--version\" ]; then"))
        let end = try #require(original.range(of: "\nfi\n", range: old.upperBound..<original.endIndex))
        let content = original[..<old.upperBound] + "\necho attempt >> \"$0.attempts\"\n" + body + original[end.lowerBound...]
        try Data(content.utf8).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
    }

    func attempts(_ file: URL) throws -> Int {
        let source = try String(contentsOf: file.appendingPathExtension("attempts"), encoding: .utf8)
        return source.split(separator: "\n").count
    }

    func cleanup() { try? FileManager.default.removeItem(at:root) }
    var calls: [String] {
        let raw = try? String(contentsOf: root.appendingPathComponent("calls"),encoding:.utf8)
        return raw?.split(separator:"\n").map(String.init) ?? []
    }
    func agent(_ path: String = "", model: String = "") -> AgentConfig {
        var a = AgentConfig.defaultRoster()[0]
        a.driver = .codexCLI
        a.binaryPath = path
        a.modelId = model
        a.id = "alpha"
        a.name = "甲"
        a.handle = "alpha"
        a.isEnabled = true
        a.canBeOrchestrator = true
        return a
    }

    func runtime(_ urls: [URL]? = nil) -> CodexRuntime {
        CodexRuntime(paths:(urls ?? [old,new]).map(\.path),configDirectory:root)
    }
    func run(_ agent: AgentConfig, via runtime: CodexRuntime, session: String? = nil, handle: ActiveRunHandle? = nil) async -> RunnerResult {
        await CLIRunner(codexRuntime: runtime).run(agent: agent, prompt:"synthetic", workingDirectory:root,
                 sessionId:session, readOnly:true, permissionMode:.safe,
                 handle:handle ?? ActiveRunHandle(agentId:agent.id,roomId:UUID()),
                 onStreamDelta:{ _ in }, onActivity:{ _ in })
    }
}

struct CodexRuntimeTests {
    @Test func numericVersionsAndPreviewBoundaries() {
        #expect(CodexVersion(output:"codex-cli 0.177.10\n")! > CodexVersion(0,177,9))
        #expect(CodexVersion(output:"codex 0.177.1-alpha.4")! < CodexVersion(0,177,1))
        #expect(CodexVersion(output:"codex-cli 1.0.0+release")! > CodexVersion(0,999,0))
        for malformed in ["", "0.177.1", "codex-cli 0.1", "codex-cli 0.-1.0", "noise 0.999.999", "codex-cli 1.2.3.4", "codex-cli 1.2.3 text",
                          "codex-cli 1.2.3+", "codex-cli 1.2.3-", "codex-cli 1.2.3-rc..2"] {
            #expect(CodexVersion(output:malformed) == nil)
        }
        #expect(CodexVersion.minimum(for:"gpt-6.3-astra") == CodexVersion(0,177,1))
        for id in ["gpt-6.2-astra", "gpt-6.2-sol"] { #expect(CodexVersion.minimum(for:id) == CodexVersion(0,166,0)) }
        #expect(CodexVersion.minimum(for:"provider/gpt-6.3-astra") == nil)
        #expect(CodexVersion.minimum(for:"gpt-6.3-astra-custom") == nil)
    }

    @Test func oldStandaloneAndNewBundledSelectCompatibleOnStartAndResume() async throws {
        let f=try CodexFixture();defer { f.cleanup() }
        let runtime=f.runtime()
        let a=await f.run(f.agent(),via:runtime)
        let b=await f.run(f.agent(model:"gpt-6.3-astra"),via:runtime,session:"resume-test")
        #expect(a.errorKind == .none && b.errorKind == .none)
        #expect(a.resolvedModel=="gpt-6.3-astra" && a.finalText=="ok" && b.finalText=="ok")
        try #require(f.calls.count==2)
        #expect(f.calls[0].hasPrefix("newer --search exec --json") && !f.calls[0].contains(" -m "))
        #expect(f.calls[1].hasPrefix("newer --search exec resume --json"))
        #expect(f.calls[1].contains(" -m gpt-6.3-astra resume-test -"))
    }

    @Test func pinCannotFallBackOrSendIncompatibleModel() async throws {
        let f=try CodexFixture();defer { f.cleanup() }
        let runtime=f.runtime()
        let v=await runtime.inventory()
        let pinned=f.agent(f.old.path)
        let status=v.readiness(for:pinned,choices:[.init(id:"gpt-6.2-sol",displayName:"Sol"),.init(id:"random",displayName:"Unknown")])
        #expect(status.pinned && status.canUseAutomatic && status.alternatives==["gpt-6.2-sol"])
        #expect(status.issue?.contains("0.177.1")==true)
        let rejected=await f.run(pinned,via:runtime,session:"original")
        #expect(rejected.blockedBeforeLaunch && rejected.sessionId=="original" && rejected.usage==nil)
        #expect(rejected.errorKind == .generic && rejected.errorMessage?.contains("未发送")==true)
        for path in [f.root.path, f.root.appendingPathComponent("missing").path,"relative/codex"] {
            let r=await f.run(f.agent(path),via:runtime)
            #expect(r.blockedBeforeLaunch && r.errorMessage?.contains("路径")==true)
        }
        #expect(f.calls.isEmpty)
        let legacy=await f.run(f.agent(f.old.path,model:"gpt-6.2-sol"),via:runtime)
        #expect(legacy.errorKind == .none && f.calls.count==1 && f.calls.first?.hasPrefix("older ")==true)
    }

    @Test func noBinaryOrOnlyOldDoesNotConsumeRequest() async throws {
        let f=try CodexFixture();defer { f.cleanup() }
        for paths in [[],[f.old]] {
            let r=await f.run(f.agent(),via:f.runtime(paths))
            #expect(r.blockedBeforeLaunch && r.errorKind == .generic)
        }
        #expect(f.calls.isEmpty)
    }

    @Test func unknownWrapperIsNotProbedForDiscovery() async throws {
        let f=try CodexFixture();defer { f.cleanup() }
        let runtime=f.runtime([])
        let wrapper=f.agent(f.old.path)
        let status=await runtime.inventory().readiness(for:wrapper)
        #expect(status.version == nil && status.issue == nil && status.path==f.old.path && f.calls.isEmpty)
        let result=await f.run(wrapper,via:runtime)
        #expect(result.errorKind == .none && f.calls.count==1)
    }

    @Test func updatedConfigIsReadEvenWithCachedVersions() async throws {
        let f=try CodexFixture();defer { f.cleanup() }
        let runtime=f.runtime([f.old])
        let before=await f.run(f.agent(),via:runtime)
        try f.setDefault("gpt-6.2-astra")
        let after=await f.run(f.agent(),via:runtime)
        #expect(before.blockedBeforeLaunch && after.errorKind == .none && f.calls.count==1)
        #expect(after.resolvedModel=="gpt-6.2-astra")
        try Data("model_provider = \"local\"\nmodel = 'gpt-6.3-astra'\n".utf8).write(to:f.root.appendingPathComponent("config.toml"))
        let custom=await runtime.inventory()
        #expect(custom.customProvider && custom.readiness(for:f.agent()).issue==nil)
    }

    @Test func stableTieUsesOriginalOrderAndUpgradeRechecksSymlink() async throws {
        let f=try CodexFixture();defer { f.cleanup() }
        let link=f.root.appendingPathComponent("link")
        let fm=FileManager.default
        try fm.createSymbolicLink(at:link,withDestinationURL:f.old)
        let runtime=f.runtime([link,f.new])
        let a=await runtime.inventory()
        #expect(a.automatic?.path==f.new.path)
        try fm.removeItem(at: link)
        try fm.createSymbolicLink(at:link,withDestinationURL:f.new)
        let b=await runtime.inventory()
        #expect(b.automatic?.path==link.path)
        try f.install(f.new,"0.188.9")
        #expect(await runtime.inventory().automatic?.version==CodexVersion(0,188,9))
        try fm.removeItem(at:f.new)
        #expect(await runtime.inventory().automatic==nil)
    }

    @Test func concurrentRoomsShareVersionProbeAndManualRefresh() async throws {
        let f=try CodexFixture();defer { f.cleanup() }
        let count=Mutex<Int>(0)
        let runtime=CodexRuntime(paths:[f.old.path,f.new.path],configDirectory:f.root,probe:{ _ in
            count.withLock { $0+=1 }
            return CodexVersion(0,177,1)
        })
        await withTaskGroup(of:Void.self) { g in
            for _ in 0..<30 { g.addTask { _=await runtime.inventory() } }
        }
        #expect(count.withLock { $0 }==2)
        _=await runtime.inventory(refresh:true)
        #expect(count.withLock { $0 }==4)
    }

    @Test func modelRejectionDoesNotRetryOrSuggestRelogin() async throws {
        let f=try CodexFixture();defer { f.cleanup() }
        try f.install(f.new,"0.177.4",reject:true)
        let result=await f.run(f.agent(),via:f.runtime())
        let note=try #require(result.errorMessage)
        #expect(result.errorKind == .generic && !result.blockedBeforeLaunch && f.calls.count==1)
        #expect(note.contains("ChatGPT") && note.contains("0.177.4") && note.contains("0.177.1"))
        #expect(!note.contains("codex login") && !note.contains("退出码"))
    }

    @Test func stopDuringProbeNeverLaunchesChat() async throws {
        let f=try CodexFixture();defer { f.cleanup() }
        let a=f.agent()
        let handle=ActiveRunHandle(agentId:a.id,roomId:UUID())
        let runtime=CodexRuntime(paths:[f.old.path],configDirectory:f.root,probe:{ _ in
            handle.cancel();return CodexVersion(0,177,5)
        })
        let result=await f.run(a,via:runtime,handle:handle)
        #expect(result.errorKind == .cancelled && result.blockedBeforeLaunch && f.calls.isEmpty)
    }

    @Test func catalogMarksAbsentPathsAndRecognizesAliasWithoutExecutingWrapper() async throws {
        let f = try CodexFixture(); defer { f.cleanup() }
        let alias = f.root.appendingPathComponent("link")
        let wrapper = f.root.appendingPathComponent("wrapper")
        let missing = f.root.appendingPathComponent("missing")
        try FileManager.default.createSymbolicLink(at:alias,withDestinationURL:f.old)
        try f.install(wrapper,"0.174.0")
        let probes = Mutex<[String]>([])
        let runtime = CodexRuntime(paths:[f.old.path,f.new.path],configDirectory:f.root,probe:{ p in
            probes.withLock { $0.append(p) }
            return p == f.old.path ? CodexVersion(0,174,0) : CodexVersion(0,177,1)
        })
        let inventory = await runtime.inventory(pinnedPaths:[alias.path,missing.path,wrapper.path,f.root.path])
        #expect(inventory.readiness(for:f.agent(alias.path)).issue?.contains("0.174.0") == true)
        #expect(inventory.readiness(for:f.agent(wrapper.path)).version == nil)
        #expect(inventory.readiness(for:f.agent(wrapper.path)).issue == nil)
        for path in [missing.path, f.root.path, "relative/file"] {
            let status = inventory.readiness(for:f.agent(path))
            #expect(status.path == nil && status.canUseAutomatic)
        }
        #expect(probes.withLock { $0 } == [f.old.path, f.new.path])
        try f.install(missing,"1.0.0")
        let refreshed = await runtime.inventory(pinnedPaths:[missing.path])
        #expect(refreshed.readiness(for:f.agent(missing.path)).issue == nil)
        #expect(probes.withLock { $0 }.count == 2)
    }

    @Test func firstProbeTimeoutAfterUpgradeRecoversBeforeSendingExactlyOnce() async throws {
        let f = try CodexFixture(); defer { f.cleanup() }
        let runtime = f.runtime()
        #expect(await runtime.inventory().automatic?.path == f.new.path)
        try f.replaceProbe(at: f.old, with: #"""
        if [ ! -f "$0.first" ]; then
          echo once > "$0.first"
          echo "codex-cli 0.000.1"
          exec /bin/sleep 30
        fi
        echo "codex-cli 0.178.0"
        exit 0
        """#)
        let result = await f.run(f.agent(), via: runtime)
        #expect(result.errorMessage == nil)
        #expect(f.calls.count == 1 && f.calls.first?.hasPrefix("older ") == true)
        let updated = await runtime.inventory()
        #expect(updated.automatic?.path == f.old.path)
        #expect(updated.automatic?.version == CodexVersion(0, 178, 0))
        #expect(try f.attempts(f.old) == 2)
    }

    @Test func invalidOutputAndNonzeroExitAreNotRetried() async throws {
        let f = try CodexFixture(); defer { f.cleanup() }
        try f.replaceProbe(at: f.old, with: "echo unrecognized\nexit 0")
        try f.replaceProbe(at: f.new, with: "echo 'codex-cli 0.178.0'\nexit 1")
        let runtime = f.runtime()
        for _ in 0..<3 {
            let inventory = await runtime.inventory()
            #expect(inventory.installations.count == 2)
            #expect(inventory.installations.allSatisfy { $0.version == nil })
        }
        #expect(try f.attempts(f.old) == 1)
        #expect(try f.attempts(f.new) == 1)
        #expect(f.calls.isEmpty)
    }

    @Test func multipleHungCLIsShareOneExtraAttemptAndKeepWorkingInstallation() async throws {
        let f = try CodexFixture(); defer { f.cleanup() }
        let third = f.root.appendingPathComponent("working")
        try f.install(third, "0.177.4")
        for url in [f.old, f.new] {
            try f.replaceProbe(at: url, with: "exec /bin/sleep 30")
        }
        let runtime = f.runtime([f.old, f.new, third])
        let found = await runtime.inventory()
        #expect(found.automatic?.path == third.path)
        #expect(found.installations.map(\.version) == [nil, nil, CodexVersion(0, 177, 4)])
        let firstAttempts = try f.attempts(f.old)
        let secondAttempts = try f.attempts(f.new)
        #expect(firstAttempts == 2)
        #expect(secondAttempts == 1)
        #expect(f.calls.isEmpty)
    }

    @Test func timedOutProbeDoesNotMaskUsableSibling() async throws {
        let f = try CodexFixture(); defer { f.cleanup() }
        try Data("#!/bin/sh\nexec /bin/sleep 30\n".utf8).write(to:f.old)
        try FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:f.old.path)
        let start = ContinuousClock.now
        let result = await f.runtime().inventory()
        #expect(result.installations.first?.version == nil)
        #expect(result.automatic?.path == f.new.path)
        #expect(start.duration(to:.now) < .seconds(8))
        #expect(f.calls.isEmpty)
    }

    @Test func settingsKeepModelAndEffortInSameTopLevelSnapshot() async throws {
        let f = try CodexFixture(); defer { f.cleanup() }
        let root = f.root.appendingPathComponent("config.toml")
        let configuration = "# model = 'unknown'\r\nmodel = \"gpt-6.3-astra\" # current\r\nmodel_reasoning_effort = 'high'\r\n[profiles.qa]\r\nmodel = 'ignored'\r\nmodel_provider='custom'"
        try Data(configuration.utf8).write(to:root)
        let inventory = await f.runtime([]).inventory()
        #expect(inventory.defaultModel == "gpt-6.3-astra" && inventory.defaultEffort == "high")
        #expect(!inventory.customProvider)
    }

    @Test func terminalFailureDoesNotOverwriteEarlierAccountDiagnosis() throws {
        let raw = "The 'gpt-6.3-astra' model is not supported when using Codex with a ChatGPT account."
        let parser = StreamEventParser(driver:.codexCLI)
        _ = parser.consume(line: #"{"type":"error","message":"\#(raw)"}"#)
        _ = parser.consume(line: #"{"type":"turn.failed","error":{"message":"request failed"}}"#)
        #expect(parser.capturedError == raw)
        let translated = CLIRunner.humanReadableError(kind:.generic,raw:raw,exitCode:1,driver:.codexCLI)
        #expect(translated.contains("0.177.1") && translated.contains("gpt-6.3-astra"))
        #expect(CodexRejection.model(in:translated)=="gpt-6.3-astra")
        #expect(CodexRejection.model(in:"执行出错（退出码 1）："+raw)=="gpt-6.3-astra")
        #expect(CodexRejection.model(in:"请求超时") == nil)
        #expect(CodexRejection.model(in:"model is not supported when using Codex with a ChatGPT account.")=="")
        #expect(CodexRejection.model(in:"The 'line\nbreak' model is not supported when using Codex with a ChatGPT account.")=="")
    }

    @Test @MainActor func rejectionCanBeRestoredOnceFromLatestSingleRecipientTurn() async throws {
        let f = try CodexFixture(); defer { f.cleanup() }
        try f.install(f.new,"0.177.4",reject:true)
        let runtime=f.runtime()
        let catalog = DriverModelCatalog(options:[ModelOption(id:"gpt-6.3-astra",displayName:"Astra"),
                                                   ModelOption(id:"gpt-6.2-sol",displayName:"Sol")],
                                         defaultModelId:"gpt-6.3-astra",codexInventory:await runtime.inventory())
        let workspace = WorkspaceManager(rootOverride:f.root.appendingPathComponent("qa"))
        let runner = CLIRunner(codexRuntime:runtime)
        let store = OrchestratorStore(workspace:workspace,runner:runner,skipAutomaticDiscovery:true)
        for _ in 0..<800 where store.isLoadingData { try await Task.sleep(for:.milliseconds(10)) }
        try #require(!store.isLoadingData)
        store.agents=[f.agent()]
        store.modelCatalogs[.codexCLI]=catalog
        store.selectPermissionMode(.safe)
        store.createNewRoom(customMemberIds:["alpha"])
        store.selectOrchestrator("alpha")
        let text="@alpha 核对排版，保持缩进。\n  合成文本。"
        #expect(store.sendUserMessage(text))
        for _ in 0..<1200 where store.anyAgentBusyInCurrentRoom { try await Task.sleep(for:.milliseconds(10)) }
        try #require(!store.anyAgentBusyInCurrentRoom)
        let failed = try #require(store.latestCodexRejection)
        #expect(failed.canRestore && failed.rejectedModel == "gpt-6.3-astra")
        #expect(failed.alternatives.map(\.id) == ["gpt-6.2-sol"])
        #expect(store.questionToRestore(failed) == text)
        let index = try #require(store.currentRoomIndex)
        let count = store.rooms[index].messages.count
        let replyIndex=count-1
        let userIndex=count-2
        let original = store.rooms[index].messages[userIndex]
        #expect(!original.canIncludeInContext)
        // Restore the legacy English receipt and exercise conservative recovery rules.
        store.rooms[index].messages[replyIndex].content = "执行出错（退出码 1）：The 'gpt-6.3-astra' model is not supported when using Codex with a ChatGPT account."
        #expect(store.questionToRestore(failed) == text)
        store.rooms[index].messages[userIndex].content = "@all 继续"
        #expect(store.questionToRestore(failed) == nil)
        store.rooms[index].messages[userIndex]=original
        store.rooms[index].messages[userIndex].decisionReplyTo=UUID()
        #expect(store.questionToRestore(failed) == nil)
        store.rooms[index].messages[userIndex]=original
        store.rooms[index].messages[userIndex].deliveries?.append(DeliveryReceipt(f.agent()))
        #expect(store.questionToRestore(failed) == nil)
        store.rooms[index].messages[userIndex]=original
        store.rooms[index].messages[replyIndex].isError=false
        #expect(store.latestCodexRejection==nil)
        store.rooms[index].messages[replyIndex].isError=true
        #expect(await store.prepareToQuit().isEmpty)

        let reopened = OrchestratorStore(workspace:workspace,runner:runner,skipAutomaticDiscovery:true)
        for _ in 0..<800 where reopened.isLoadingData { try await Task.sleep(for:.milliseconds(10)) }
        reopened.modelCatalogs[.codexCLI] = catalog
        reopened.selectRoom(failed.roomID)
        let legacy = try #require(reopened.latestCodexRejection)
        #expect(reopened.questionToRestore(legacy)==text)
        reopened.chooseCodexAlternative("unknown",after:legacy)
        #expect(reopened.agents.first(where:{$0.id=="alpha"})?.modelId == "")
        reopened.chooseCodexAlternative("gpt-6.2-sol",after:legacy)
        #expect(reopened.agents.first(where:{$0.id=="alpha"})?.modelId == "gpt-6.2-sol")
        #expect(reopened.questionToRestore(legacy)==nil)
        let updated = try #require(reopened.latestCodexRejection)
        #expect(reopened.questionToRestore(updated)==text)
        #expect(reopened.currentRoom?.messages.count==count && !reopened.anyAgentBusyInCurrentRoom)
        reopened.createNewRoom(title:"另一个任务",customMemberIds:["alpha"])
        #expect(reopened.questionToRestore(updated)==nil)
        reopened.selectRoom(failed.roomID)
        try f.install(f.new,"0.177.4")
        #expect(reopened.sendUserMessage(text))
        for _ in 0..<1200 where reopened.anyAgentBusyInCurrentRoom { try await Task.sleep(for:.milliseconds(10)) }
        #expect(reopened.latestCodexRejection==nil && reopened.questionToRestore(updated)==nil)
        #expect(reopened.currentRoom?.messages.last?.content=="ok")
        #expect(reopened.currentRoom?.messages.count == count+2)
        #expect(await reopened.prepareToQuit().isEmpty)
    }

    @Test func reconnectNoticeCanRecoverWithoutStoppingTypingOrLaunchingAnotherRequest() async throws {
        let f = try CodexFixture(); defer { f.cleanup() }
        let runtime = f.runtime([])
        let notice = #"{"type":"error","message":"Reconnecting... 1/5"}"#
        let answer = #"{"type":"item.completed","item":{"id":"m","type":"agent_message","text":"恢复后的完整回复"}}"#
        let done = #"{"type":"turn.completed"}"#
        let parser = StreamEventParser(driver:.codexCLI)
        let interruption = parser.consume(line:notice)
        #expect(!interruption.outputEnded && interruption.textDelta == nil && interruption.activity != nil)
        _ = parser.consume(line:answer)
        #expect(parser.consume(line:done).outputEnded)
        #expect(parser.capturedError == nil && parser.confirmedCompletion)
        #expect(parser.finalAccumulatedText()=="恢复后的完整回复")

        var n=0
        for (frames,kind) in [
            ([notice,answer,done],RunnerErrorKind.none),
            ([notice,answer],.network),
            ([notice,#"{"type":"turn.failed","error":{"message":"terminal failure"}}"#,done],.generic),
            ([#"{"type":"error","message":"fatal failure"}"#,answer,done],.generic),
            ([#"{"type":"error","message":"Reconnecting is not supported"}"#,answer,done],.generic)
        ] {
            let shell="#!/bin/sh\necho one >>calls\n/bin/cat >/dev/null\n/bin/cat <<'END'\n"+frames.joined(separator:"\n")+"\nEND\n"
            try Data(shell.utf8).write(to:f.old,options:.atomic)
            try FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:f.old.path)
            let result=await f.run(f.agent(f.old.path),via:runtime)
            n+=1
            #expect(result.errorKind == kind)
            if frames.contains(answer) { #expect(result.finalText=="恢复后的完整回复") }
            #expect(f.calls.count == n)
        }
    }
}
