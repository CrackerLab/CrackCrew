import GlassCrewCore
import SwiftUI

/// A static SwiftUI fallback also works in inactive scenes and with Reduce Motion.
struct TypingBubble: View, Equatable {
    let label: String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var scheme

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.label == rhs.label }

    var body: some View {
        Group {
            if reduceMotion || scenePhase != .active {
                dots(at: nil)
            } else {
                ActivityIndicator(style: .typing, color: .primary)
                    .frame(width: 36, height: 14)
                    .accessibilityHidden(true)
            }
        }
        .frame(width: 55, height: 32)
        .background(Capsule().fill(GlassTheme.incomingBubbleFill(scheme)))
        .overlay(alignment: .bottomLeading) {
            ZStack {
                Circle().frame(width: 10, height: 10).offset(x: 2, y: 1)
                Circle().frame(width: 5, height: 5).offset(x: -5, y: 7)
            }
            .foregroundStyle(GlassTheme.incomingBubbleFill(scheme))
        }
        .padding(.bottom, 5)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(label))
    }

    private func dots(at time: TimeInterval?) -> some View {
        HStack(spacing: 4) {
            ForEach(0..<3, id: \.self) { index in
                let amount = Self.pulse(time: time, index: index)
                Circle()
                    .fill(Color.primary.opacity(0.29 + 0.35 * amount))
                    .frame(width: 7.5, height: 7.5)
                    .scaleEffect(0.91 + 0.12 * amount)
                    .offset(y: 0.8 - 2.7 * amount)
            }
        }
        .accessibilityHidden(true)
    }

    nonisolated static func pulse(time: TimeInterval?, index: Int) -> Double {
        guard let time else { return 0.38 }
        let interval = 1.25
        let t = (time + interval - 0.15 * Double(index)).truncatingRemainder(dividingBy: interval)
        guard t >= 0 && t <= 0.62 else { return 0 }
        return 0.5 - 0.5 * cos(2 * .pi * t / 0.62)
    }
}

struct ReplyProgressView: View, Equatable {
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.isStreaming == rhs.isStreaming && lhs.steps == rhs.steps && lhs.accent == rhs.accent
    }

    let steps: [ToolActivity]
    let isStreaming: Bool
    let accent: Color

    @AppStorage("glasscrew.expandLiveProgress") private var expandLiveProgress = true
    @State private var expanded: Bool?
    @State private var showEarlier = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let showSteps = expanded ?? (isStreaming && expandLiveProgress)
        let limited = isStreaming && !showEarlier
        let visible = steps.suffix(limited ? 3 : steps.count)
        VStack(alignment: .leading, spacing: 5) {
            Button {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                    expanded = !showSteps
                    if showSteps { showEarlier = false }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: showSteps ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .frame(width: 10)
                    Text("进度 · \(steps.count) 步")
                        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                        .fixedSize()

                }
                .foregroundStyle(GlassTheme.textSecondary)
                .frame(minHeight: 20)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(showSteps ? "已展开" : "已收起")
            .help(showSteps ? "收起本次进度" : "查看本次公开进度与工具操作")

            if showSteps {
                if visible.count < steps.count {
                    Button("查看更早的 \(steps.count - visible.count) 步") { showEarlier = true }
                        .font(.system(size: 11))
                        .buttonStyle(.link)
                        .padding(.leading, 12)
                }
                ForEach(visible) { step in
                    progressBubble(step)
                }
            }
        }
    }

    private func progressBubble(_ step: ToolActivity) -> some View {
        let isSummary = step.isProgressSummary == true
        return HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: isSummary ? "text.bubble" : "wrench.and.screwdriver")
                .foregroundStyle(isSummary ? accent : GlassTheme.textSecondary)
                .font(.system(size: 11, weight: .medium))
                .accessibilityHidden(true)
            Text(verbatim: step.label)
                .font(.system(size: isSummary ? 13 : 12))
                .foregroundStyle(isSummary ? GlassTheme.textPrimary : GlassTheme.textSecondary)
                .lineSpacing(2.5)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, isSummary ? 8 : 6)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(isSummary ? accent.opacity(scheme == .dark ? 0.14 : 0.075) : GlassTheme.subtlePillFill(scheme))
        )
        .accessibilityElement(children: .combine)
    }
}
