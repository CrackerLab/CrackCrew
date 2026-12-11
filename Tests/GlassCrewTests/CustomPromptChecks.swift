import Foundation
import Testing
@testable import GlassCrewCore

@Test(arguments: [
    #"printf '%s' pre{{prompt}}post"#,
    #"printf '%s' "pre{{prompt}}post""#,
    #"printf '%s' 'pre{{prompt}}post'"#,
    #"printf '%s' pre"{{prompt}}"post"#,
    #"printf '%s' pre'{{prompt}}'post"#
])
func customCLIPreservesPromptAsOneArgument(template: String) async throws {
    let directory = try testDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let prompt = #"中文 '单引号' "双引号" $HOME * ; & 反斜杠 \ 尾部"#
    var agent = AgentConfig.defaultRoster()[0]
    agent.driver = .customCLI
    agent.customCommandTemplate = template

    #expect(!CLIRunner.expandCustomCLITemplate(template).contains(prompt))
    let result = await CLIRunner().run(
        agent: agent, prompt: prompt, workingDirectory: directory, sessionId: nil,
        permissionMode: .safe, handle: ActiveRunHandle(agentId: agent.id, roomId: UUID()),
        onStreamDelta: { _ in }, onActivity: { _ in }
    )
    #expect(result.errorKind == .none)
    #expect(result.finalText == "pre\(prompt)post")
}
