import SwiftUI
import GlassCrewCore

/// Implicit Dynamic Island for active supervisor review + progressive-disclosure Watchdog HUD.
/// Renders ZERO height, ZERO chrome, and ZERO timer wakeups when idle.
struct WatchdogBannerView: View {
    @ObservedObject var store: OrchestratorStore
    @Environment(\.colorScheme) private var scheme

    private var activeReview: ActiveReviewState? {
        store.currentRoomActiveReview
    }

    private var activeWatchdog: WatchdogConfig? {
        guard let wd = store.currentRoom?.watchdog, wd.isEnabled else { return nil }
        return wd
    }

    private var hasAnyVisibleContent: Bool {
        activeReview != nil || store.pendingWatchdogProposal != nil || activeWatchdog != nil
    }

    var body: some View {
        Group {
            if hasAnyVisibleContent {
                TimelineView(.periodic(from: .now, by: 1.0)) { context in
                    let now = context.date
                    VStack(spacing: 8) {
                        if let review = activeReview {
                            activeReviewIsland(review, now: now)
                                .transition(
                                    .asymmetric(
                                        insertion: .scale(scale: 0.92, anchor: .top).combined(with: .opacity),
                                        removal: .scale(scale: 0.95, anchor: .top).combined(with: .opacity)
                                    )
                                )
                        }

                        if let proposal = store.pendingWatchdogProposal {
                            watchdogProposalCard(proposal)
                                .transition(.move(edge: .top).combined(with: .opacity))
                        }

                        if let room = store.currentRoom, let wd = activeWatchdog {
                            activeWatchdogPill(room: room, wd: wd, now: now)
                                .transition(.scale(scale: 0.96, anchor: .top).combined(with: .opacity))
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 2)
                    .padding(.bottom, 6)
                }
            }
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.86), value: activeReview?.id)
        .animation(.spring(response: 0.30, dampingFraction: 0.85), value: store.pendingWatchdogProposal?.id)
        .animation(.spring(response: 0.30, dampingFraction: 0.85), value: activeWatchdog?.isEnabled)
    }

    private func activeReviewIsland(_ review: ActiveReviewState, now: Date) -> some View {
        HStack(spacing: 8) {
            AppleStatusDot(color: review.accent.color, isActive: true, size: 6)

            Text(review.headline)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(GlassTheme.textPrimary)

            if !review.stageLabel.isEmpty {
                Text("·")
                    .font(.system(size: 12))
                    .foregroundColor(GlassTheme.textTertiary)

                Text(review.stageLabel)
                    .font(.system(size: 11.5))
                    .foregroundColor(GlassTheme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 260, alignment: .leading)
            }

            Text(elapsedText(since: review.startedAt, now: now))
                .font(.system(size: 11).monospacedDigit())
                .foregroundColor(GlassTheme.textSecondary)
                .padding(.leading, 2)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .liquidGlassCapsule(interactive: false, tint: review.accent.color)
    }

    private func watchdogProposalCard(_ proposal: PendingWatchdogProposal) -> some View {
        HStack(spacing: 12) {
            AppleStatusDot(color: GlassTheme.appleOrange, isActive: true, size: 7)

            VStack(alignment: .leading, spacing: 2) {
                Text("开启定时监工？")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(GlassTheme.textPrimary)
                Text("\(proposal.supervisorName) 每 \(proposal.intervalMinutes) 分钟巡检 \(proposal.targetName)（最多自动重启 \(proposal.maxRestarts) 次）")
                    .font(.system(size: 11.5))
                    .foregroundColor(GlassTheme.textSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 12)

            Button("忽略") {
                withAnimation(.easeOut(duration: 0.2)) {
                    store.dismissWatchdogProposal()
                }
            }
            .buttonStyle(.plain)
            .font(.system(size: 12))
            .foregroundColor(GlassTheme.textSecondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)

            Button {
                withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                    store.confirmWatchdogProposal(proposal)
                }
            } label: {
                Text("启动监工")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(GlassTheme.userBubbleBlue(scheme)))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: 720)
        .liquidGlassCard(cornerRadius: 16, interactive: false)
    }

    private func activeWatchdogPill(room: TaskRoom, wd: WatchdogConfig, now: Date) -> some View {
        let targetName = store.agents.first(where: { $0.id == wd.targetAgentId })?.name ?? wd.targetAgentId
        let supName = store.agents.first(where: { $0.id == wd.supervisorAgentId })?.name ?? wd.supervisorAgentId

        let waiting = !room.openDecisionIDs.isEmpty
        return HStack(spacing: 8) {
            AppleStatusDot(color: GlassTheme.appleOrange, isActive: true, size: 6)

            Text(waiting ? "等你决定，巡检暂停" : "监工中")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(GlassTheme.textPrimary)

            Text("\(supName) → \(targetName)")
                .font(.system(size: 11.5))
                .foregroundColor(GlassTheme.textSecondary)

            if !waiting, let next = wd.nextCheckAt {
                Text("·")
                    .foregroundColor(GlassTheme.textTertiary)
                Text("下次 \(countdownText(to: next, now: now))")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundColor(GlassTheme.textSecondary)
            }

            if wd.restartsUsed > 0 {
                Text("· 重启 \(wd.restartsUsed)/\(wd.maxRestarts)")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundColor(GlassTheme.appleOrange)
            }

            Rectangle()
                .fill(GlassTheme.hairline(scheme))
                .frame(width: 0.5, height: 12)
                .padding(.horizontal, 2)

            Button {
                store.runWatchdogCheckNow(roomId: room.id)
            } label: {
                Text("立即巡检")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(GlassTheme.textPrimary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(GlassTheme.subtlePillFill(scheme)))
            }
            .buttonStyle(.plain)
            .disabled(waiting)

            Button {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                    store.stopWatchdog(roomId: room.id)
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundColor(GlassTheme.textSecondary)
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(GlassTheme.subtlePillFill(scheme)))
            }
            .buttonStyle(.plain)
            .help("停止定时监工")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .liquidGlassCapsule(interactive: false)
    }

    private func elapsedText(since start: Date, now: Date) -> String {
        let secs = max(0, Int(now.timeIntervalSince(start)))
        return String(format: "%02d:%02d", secs / 60, secs % 60)
    }

    private func countdownText(to date: Date, now: Date) -> String {
        let diff = max(0, Int(date.timeIntervalSince(now)))
        if diff < 60 { return "\(diff)秒" }
        let mins = diff / 60
        if mins < 60 { return "\(mins)分钟" }
        let hrs = mins / 60
        let rem = mins % 60
        return rem == 0 ? "\(hrs)小时" : "\(hrs)小时\(rem)分"
    }
}
