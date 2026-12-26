import Foundation

struct ReviewFileChange: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case added, modified, deleted, recorded

        var label: String {
            switch self {
            case .added: return "新建"
            case .modified: return "修改"
            case .deleted: return "删除"
            case .recorded: return "历史文件卡片"
            }
        }
    }

    let path: String
    let kind: Kind

    init(path: String, kind: Kind) {
        self.path = path
        self.kind = kind
    }

    init(_ change: WorkspaceHistory.Change) {
        path = change.path
        switch change.kind {
        case .added: kind = .added
        case .modified: kind = .modified
        case .deleted: kind = .deleted
        }
    }
}

struct ReviewReceipt: Codable, Equatable, Sendable {
    let targetAgentID: String?
    let subjectReplyID: UUID?
    let subjectRequestID: UUID?
    let namedPaths: [String]
}

struct ReviewEvidence {
    let receipt: ReviewReceipt
    let subject: ChatMessage?
    let isFollowUp: Bool

    init(review: ActiveReviewState, responseID: UUID?, room: TaskRoom, instruction: String) {
        let target = review.targetAgentId
        subject = room.messages.last { message in
            message.senderType == .agent && !message.isStreaming && message.reviewReceipt == nil &&
                message.agentId != review.supervisorAgentId &&
                (responseID.map { message.id == $0 } ?? (target == nil || message.agentId == target)) &&
                (!message.isError || !message.fileCards.isEmpty || message.workspaceChanges?.isEmpty == false)
        }
        let scope = ReviewReceipt(targetAgentID: subject?.agentId ?? target,
                                  subjectReplyID: subject?.id,
                                  subjectRequestID: subject?.sourceUserMessageID,
                                  namedPaths: Self.explicitPaths(in: instruction))
        receipt = scope
        let requestedFollowUp = instruction.range(
            of: #"再(?:次|复核|审核|审查|审阅|检查|看)|第二轮|二轮复核|复审|复核上次|(?i:\bfollow[- ]up\b|\bsecond\s+review\b|\bre[- ]review\b)"#,
            options: .regularExpression
        ) != nil
        isFollowUp = room.messages.reversed().contains { message in
            guard let earlier = message.reviewReceipt, !message.isError, !message.isStreaming,
                  earlier.targetAgentID == scope.targetAgentID,
                  earlier.namedPaths == scope.namedPaths || (requestedFollowUp && scope.namedPaths.isEmpty) else { return false }
            if let reply = scope.subjectReplyID, earlier.subjectReplyID == reply { return true }
            if let request = scope.subjectRequestID, earlier.subjectRequestID == request { return true }
            return requestedFollowUp && (scope.targetAgentID != nil || !scope.namedPaths.isEmpty)
        }
    }

    private static func explicitPaths(in instruction: String) -> [String] {
        let pattern = #"[\p{L}\p{N}_./-]+\.[A-Za-z][A-Za-z0-9]{0,11}\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let text = instruction as NSString
        let paths = regex.matches(in: instruction, range: NSRange(location: 0, length: text.length))
            .map { text.substring(with: $0.range) }
        return Set(paths).sorted()
    }

    func prompt(targetName: String, changes: [ReviewFileChange]?) -> String {
        var result = """
        [审阅模式] 审查「\(targetName)」。以只读方式检查，并在聊天中给出结论。
        已核实的发现须注明证据（文件路径与行号、文档位置或实际观察输出），标为高/中/低风险，写清在当前场景的触发条件和影响。
        尚未核实的线索放进「没法核实的」，说明缺少什么证据。同根因合并成一条并列出相关位置。只有风格差异的项目不列。
        """
        if isFollowUp {
            result += """

            [同一对象的后续复核] 只核对新改部分，报告新出现的高风险或中风险。对方已经说明保留且给出依据的设计结案，除非新证据说明它引入了新的风险。没有新问题就明确结案，停止反复派发复核。
            """
        }
        result += "\n\n[来源轮次的实际文件变更]"
        guard let changes else { return result + "\n没有可核实的变更记录，按用户指定范围直接检查。" }
        if changes.isEmpty { return result + "\n该轮未记录文件改动。" }

        var shown = 0
        var remainingBytes = 2_048
        for change in changes.prefix(25) {
            let line = "\n- \(change.kind.label) \(String(reflecting: change.path))"
            guard line.utf8.count <= remainingBytes else { break }
            result += line
            remainingBytes -= line.utf8.count
            shown += 1
        }
        if shown < changes.count { result += "\n另有 \(changes.count - shown) 项变更，按审查范围查看相关文件或检查点。" }
        return result
    }
}
