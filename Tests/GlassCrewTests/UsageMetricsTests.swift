import Foundation
import Testing
@testable import GlassCrewCore

struct UsageMetricsTests {
    private func entry(_ model: String, _ cost: Double?, pool: Bool = false) -> UsageLedgerEntry {
        let usage = TokenUsageSnapshot(inputTokens: 670, outputTokens: 10, cacheReadTokens: 600,
                                       totalTokens: 80, costUSD: cost)
        return UsageLedgerEntry(roomId: UUID(), roomTitle: "群", agentId: "one", agentName: "甲",
                                driver: .opencodeCLI, modelId: model, usage: usage,
                                durationSeconds: 2, isFreePool: pool)
    }

    @Test func distinguishNormalizedAndOriginalTotals() {
        let bill = UsageMetrics(entries: [entry("opencode/model", 0.25, pool: true)])
        #expect(bill.ledgerTokens == 80 && bill.totalTokens == 680)
        #expect(bill.uncachedInputTokens == 70 && bill.cacheReadTokens == 600)
        #expect(bill.knownCostUSD == 0.25 && bill.reportedCostCount == 1)
        #expect(!bill.allZeroReported && bill.costLabel == "上报")
        #expect(TokenUsageSnapshot(totalTokens: 17).processingTokens == 17)
    }

    @Test func distinguishZeroUnknownAndPartialCosts() {
        let missing = entry("opencode/example", nil, pool: true)
        let zero = entry("opencode/example", 0, pool: true)
        let tiny = entry("model-free", 0.000001, pool: true)
        #expect(UsageMetrics(entries: [missing]).costDisplay == "未知")
        #expect(UsageMetrics(entries: [entry("other", nil)]).costDisplay == "未知")
        #expect(UsageMetrics(entries: [zero]).allZeroReported)
        for rows in [[zero, missing, tiny], [tiny, missing, zero]] {
            let bill = UsageMetrics(entries: rows)
            #expect(bill.unknownCostCount == 1 && bill.reportedCostCount == 2)
            #expect(bill.costDisplay == "<$0.0001*" && !bill.allZeroReported)
        }
        let estimate = UsageMetrics(entries: [entry("gpt-test", nil), tiny])
        #expect(estimate.estimatedCostCount == 1 && estimate.reportedCostCount == 1)
        #expect(estimate.costLabel == "含估算" && estimate.knownCostUSD > 0.000001)
    }
}
