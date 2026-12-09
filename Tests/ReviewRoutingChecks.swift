import Foundation

extension StabilityTests {
    @MainActor func testReviewDoesNotInterceptWorkspaceActions() {
        var reviewer = AgentConfig.defaultRoster()[0]
        reviewer.id = "checkpoint-author"
        reviewer.handle = "checkpoint-author"
        reviewer.isEnabled = true
        let requests: [(String, Bool)] = [
            ("@checkpoint-author Delete this report", false),
            ("@checkpoint-author 先检查一下，然后执行 git checkout release", false),
            ("@checkpoint-author check this and run `git switch release`", false),
            ("@checkpoint-author check this and refactor the parser", false),
            ("@checkpoint-author 帮我检查并重构解析器", false),
            ("@checkpoint-author 先检查一下再运行git checkout release", false),
            ("@checkpoint-author 审查 `git checkout` 的文档", true),
            ("@checkpoint-author check this and run git checkout --help", true),
            ("@checkpoint-author check this", true)
        ]
        for (text, isReview) in requests {
            let review = WatchdogService.detectExplicitReview(in: text, mentionedAgents: [reviewer],
                                                               allAgents: [reviewer], recentMessages: [])
            checkEqual(review != nil, isReview)
        }
    }
}
