import Foundation

/// The list is stored with the question so a queued recipient remains visible even after a crash.
struct DeliveryReceipt: Codable, Equatable, Sendable {
    enum Phase: String, Codable, Sendable {
        case queued, running, succeeded, stopped, failed, unsent, interrupted

        var label: String {
            switch self {
            case .queued: "等待发送"
            case .running: "执行中"
            case .succeeded: "已回复"
            case .stopped: "已停止"
            case .failed: "执行失败"
            case .unsent: "未发送"
            case .interrupted: "运行中断"
            }
        }

        var pending: Bool { self == .queued || self == .running }
    }
    let agentID: String
    let handle: String
    var phase: Phase = .queued

    init(_ agent: AgentConfig) {
        agentID = agent.id
        handle = agent.handle
    }
}

extension ChatMessage {
    public var deliverySummary: String? {
        guard let deliveries, !deliveries.isEmpty else { return nil }
        if deliveries.count == 1, deliveries.first?.phase == .succeeded { return nil }
        return deliveries.map { "@\($0.handle) \($0.phase.label)" }.joined(separator: " · ")
    }

    var hasSuccessfulDelivery: Bool {
        deliveries?.contains(where: { $0.phase == .succeeded }) == true
    }

    mutating func updateDelivery(_ recipient: AgentConfig, _ phase: DeliveryReceipt.Phase) {
        guard var records = deliveries else { return }
        if let i = records.lastIndex(where: { $0.agentID == recipient.id && $0.phase.pending }) {
            records[i].phase = phase
        } else {
            var record = DeliveryReceipt(recipient)
            record.phase = phase
            records.append(record)
        }
        deliveries = records
        reconcileDelivery()
    }

    mutating func closeOutstandingDeliveries(reopening: Bool) {
        if var records = deliveries {
            for i in records.indices where records[i].phase.pending {
                if records[i].phase == .queued { records[i].phase = .unsent }
                else if reopening { records[i].phase = .interrupted }
            }
            deliveries = records
            reconcileDelivery()
        } else if awaitingDispatch == true {
            awaitingDispatch = nil
            isError = true
        }
    }

    private mutating func reconcileDelivery() {
        guard let deliveries else { return }
        if deliveries.contains(where: { $0.phase == .running }) || !deliveries.contains(where: { $0.phase.pending }) {
            awaitingDispatch = nil
        }
        isError = !hasSuccessfulDelivery && !deliveries.contains(where: { $0.phase.pending })
    }
}
