import Foundation

extension TokenUsageSnapshot {
    /// Input includes cache reads. Keep the historical total intact and avoid double-counting thought tokens.
    public var processingTokens: Int {
        let combined = inputTokens + outputTokens
        return combined > 0 ? combined : effectiveTotalTokens
    }
}

public struct UsageMetrics: Sendable {
    public private(set) var totalTokens: Int = 0
    public private(set) var inputTokens: Int = 0
    public private(set) var outputTokens: Int = 0
    public private(set) var thinkingTokens: Int = 0
    public private(set) var cacheReadTokens: Int = 0
    public private(set) var uncachedInputTokens: Int = 0
    public private(set) var callCount: Int = 0
    public private(set) var unreportedCallCount: Int = 0
    public private(set) var zeroCostCount = 0
    public private(set) var ledgerTokens = 0
    public private(set) var reportedCostCount = 0
    public private(set) var estimatedCostCount = 0
    public var unknownCostCount: Int { callCount - reportedCostCount - estimatedCostCount }
    public var allZeroReported: Bool { callCount > 0 && zeroCostCount == callCount }
    public var costLabel: String {
        if unknownCostCount == callCount { return "未知" }
        if unknownCostCount > 0 { return "部分小计" }
        if estimatedCostCount == 0 { return "上报" }
        return reportedCostCount == 0 ? "估算" : "含估算"
    }
    public var costDisplay: String {
        guard unknownCostCount < callCount else { return "未知" }
        let amount = Self.formatUSD(knownCostUSD)
        return unknownCostCount > 0 ? amount + "*" : amount
    }

    public static func formatUSD(_ amount: Double) -> String {
        guard amount.isFinite, amount >= 0 else { return "未知" }
        if amount == 0 { return "$0.00" }
        if amount < 0.0001 { return "<$0.0001" }
        if amount < 0.01 { return String(format: "$%.4f", amount) }
        if amount < 10 { return String(format: "$%.3f", amount) }
        return String(format: "$%.2f", amount)
    }

    public private(set) var avgDurationSeconds: Double = 0
    public private(set) var knownCostUSD: Double = 0
    public private(set) var savedByCacheUSD: Double = 0

    public var cacheHitRate: Double {
        guard inputTokens > 0 else { return 0 }
        return min(1.0, max(0.0, Double(cacheReadTokens) / Double(inputTokens)))
    }

    public init(entries: [UsageLedgerEntry]) {
        self.callCount = entries.count
        var durSum: Double = 0
        for e in entries {
            if e.usageReported == false { unreportedCallCount += 1 }
            ledgerTokens += e.usage.effectiveTotalTokens
            totalTokens += e.usage.processingTokens
            inputTokens += e.usage.inputTokens
            outputTokens += e.usage.outputTokens
            thinkingTokens += e.usage.thinkingTokens
            cacheReadTokens += e.usage.cacheReadTokens
            uncachedInputTokens += e.usage.uncachedInputTokens
            durSum += e.durationSeconds
            if let cost = e.usage.costUSD, cost.isFinite, cost >= 0 {
                reportedCostCount += 1
                if cost == 0 { zeroCostCount += 1 }
                knownCostUSD += cost
                continue
            }
            // A pool tag or provider prefix alone does not establish the price of a call.
            guard e.usageReported != false, !e.isFreePool, !e.modelId.lowercased().contains("-free"),
                  e.usage.inputTokens > 0 || e.usage.outputTokens > 0,
                  let r = Self.rates(for: e.modelId) else { continue }
            let uncached = Double(e.usage.uncachedInputTokens) / 1_000_000
            let cached = Double(e.usage.cacheReadTokens) / 1_000_000
            let output = Double(e.usage.outputTokens) / 1_000_000
            estimatedCostCount += 1
            knownCostUSD += uncached * r.inputPer1M + cached * r.cacheReadPer1M + output * r.outputPer1M
            savedByCacheUSD += cached * max(0, r.inputPer1M - r.cacheReadPer1M)
        }
        self.avgDurationSeconds = entries.isEmpty ? 0 : (durSum / Double(entries.count))
    }

    static func compressionInputEstimate(agent: AgentConfig, tokens: Int) -> String {
        if tokens == 0 { return "$0.00" }
        guard !agent.isFreePoolAgent, !agent.modelId.lowercased().contains("-free"),
              let rate = rates(for: agent.modelId) else { return "未知" }
        return formatUSD(Double(tokens) * rate.inputPer1M / 1_000_000)
    }

    private struct Rates {
        let inputPer1M: Double
        let cacheReadPer1M: Double
        let outputPer1M: Double
    }

    // Legacy local reference rates, used only when an identifiable family lacks a reported cost.
    private static func rates(for modelId: String) -> Rates? {
        let lower = modelId.lowercased().split(separator: "/").last.map(String.init) ?? ""
        if lower.hasPrefix("deepseek") {
            return lower.contains("pro") || lower.contains("reasoner")
                ? Rates(inputPer1M: 0.55, cacheReadPer1M: 0.07, outputPer1M: 2.19)
                : Rates(inputPer1M: 0.27, cacheReadPer1M: 0.03, outputPer1M: 1.10)
        }
        if lower.hasPrefix("claude-opus") {
            return Rates(inputPer1M: 15.0, cacheReadPer1M: 1.50, outputPer1M: 75.0)
        }
        if lower.hasPrefix("claude") {
            return Rates(inputPer1M: 3.0, cacheReadPer1M: 0.30, outputPer1M: 15.0)
        }
        if lower.hasPrefix("minimax") {
            return Rates(inputPer1M: 0.30, cacheReadPer1M: 0.03, outputPer1M: 1.20)
        }
        if lower.hasPrefix("hydrogen") || lower.hasPrefix("flash") || lower.hasPrefix("mini") || lower.hasPrefix("luna") {
            return Rates(inputPer1M: 0.30, cacheReadPer1M: 0.075, outputPer1M: 1.20)
        }
        if lower.hasPrefix("carbon") || lower.hasPrefix("astra") || lower.hasPrefix("terra") {
            return Rates(inputPer1M: 1.25, cacheReadPer1M: 0.31, outputPer1M: 5.0)
        }
        if lower.hasPrefix("neon") || lower.hasPrefix("gemini") {
            return Rates(inputPer1M: 2.00, cacheReadPer1M: 0.20, outputPer1M: 12.0)
        }
        if lower.hasPrefix("gpt") {
            return Rates(inputPer1M: 2.50, cacheReadPer1M: 0.25, outputPer1M: 10.0)
        }
        return nil
    }
}
