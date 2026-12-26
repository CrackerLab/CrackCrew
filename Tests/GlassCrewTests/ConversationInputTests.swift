import Foundation
import Testing
@testable import GlassCrewCore

struct ConversationInputTests {
    private func crew() -> [AgentConfig] {
        ["alpha", "beta"].map { handle in
            var agent = AgentConfig.defaultRoster()[0]
            agent.id = handle
            agent.handle = handle
            agent.name = handle == "alpha" ? "小甲" : "小乙"
            agent.isEnabled = true
            return agent
        }
    }

    @Test(arguments: [
        "a@beta.example", "beta+tag@beta.io", "读 https://app.invalid/@beta/m", "请看 [页面](https://x.invalid?q=@beta)",
        "> @beta 引用", "    @beta 缩进", "展示 `@all`", "使用 @all 的语法是什么", "\\@beta",
        "~~~text\r\n@all\r\n~~~", "```swift\n@beta", "示例 ``a`@beta``", "「@beta」"
    ])
    func examplesAreNotRecipients(_ text: String) {
        let agents = crew()
        #expect(ControlProtocolParser.mentionedAgents(in: text, candidates: agents, broadcast: agents).isEmpty)
    }

    @Test(arguments: ["@beta请归纳", "＠beta 请归纳", "让@beta整理", "@小乙请整理", "@BeTa，整理", "@beta @beta"])
    func mixedLanguageMentions(_ text: String) {
        let agents = crew()
        let targets = ControlProtocolParser.mentionedAgents(in: text, candidates: agents, broadcast: agents)
        #expect(targets.map(\.id) == ["beta"])
    }

    @Test func ambiguityRefusesToGuess() {
        var agents = crew()
        agents[1].handle = agents[0].handle
        let found = ControlProtocolParser.mentionedAgents(in: "@alpha 请归纳", candidates: agents, broadcast: agents)
        #expect(found.isEmpty)
    }

    @Test func examplesCannotCreateOrRemovePlans() {
        let plan = "[[TODO]]\n- [ ] 一 | @alpha\n- [ ] 二 | @beta\n[[/TODO]]"
        for text in ["```text\n" + plan + "\n```", "~~~\n" + plan, "`" + plan + "`", "> " + plan,
                     "请解释 " + plan, plan + "\n只是一个例子", "[[TODO]]\n无效示例\n[[/TODO]]"] {
            let (body, items) = ControlProtocolParser.parseTodoBlock(from: text)
            #expect(items == nil)
            #expect(body == text)
        }
        let sample = "```\n" + plan + "\n```"
        let mixed = sample + "\n" + plan + "\n[[NEXT: @alpha | 开始]]"
        let (body, items) = ControlProtocolParser.parseTodoBlock(from: mixed)
        #expect(body.contains(sample))
        #expect(items?.count == 2)
        #expect(ControlProtocolParser.parseRelayDirective(from: body).1?.targetHandle == "alpha")
    }

    @MainActor @Test func examplesDoNotTriggerAlternativeControlPaths() {
        let handles: Set<String> = ["alpha", "beta"]
        let plan = "1. @alpha 编写\n2. @beta 审核"
        #expect(ControlProtocolParser.extractNaturalNumberedPlan(from: "```\n" + plan + "\n```", knownHandles: handles).isEmpty)
        #expect(ControlProtocolParser.extractNaturalNumberedPlan(from: plan, knownHandles: handles).count == 2)
        let filePlan = "1. `@beta` @alpha 编辑 `notes.md`\n2. @beta 审核"
        let items = ControlProtocolParser.extractNaturalNumberedPlan(from: filePlan, knownHandles: handles)
        #expect(items.first?.assigneeHandle == "alpha")
        #expect(items.first?.title.contains("notes.md") == true)
        let message = "@alpha 做项目，@beta 每隔1小时定时巡检"
        #expect(WatchdogService.detectWatchdogProposal(in: "```\n" + message + "\n```", roomId: UUID(), agents: crew()) == nil)
        #expect(WatchdogService.detectWatchdogProposal(in: message, roomId: UUID(), agents: crew()) != nil)
    }
}
