import SwiftUI
import GlassCrewCore

struct CheckpointUndoPopover: View {
    @ObservedObject var store: OrchestratorStore
    @Binding var isPresented: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let checkpoint = store.currentCheckpointPreview
        let preview = checkpoint?.files.changes ?? []
        let actor = checkpoint.flatMap { store.undoAttributionName(for: $0) }

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(GlassTheme.appleBlue)
                Text("检查点回退")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(GlassTheme.textPrimary)
                Spacer()
                if let actor, !actor.isEmpty {
                    Text(actor)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(GlassTheme.textSecondary)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(GlassTheme.subtlePillFill(scheme)))
                }
            }

            if preview.isEmpty {
                Text(store.isLoadingCheckpointPreview ? "正在读取上一轮文件改动明细…" : "没有可回退的检查点。")
                    .font(.system(size: 11))
                    .foregroundColor(GlassTheme.textTertiary)
                    .padding(.vertical, 4)
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    Text("即将回退以下 \(preview.count) 处文件改动：")
                        .font(.system(size: 11))
                        .foregroundColor(GlassTheme.textSecondary)

                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(spacing: 4) {
                            ForEach(preview, id: \.path) { change in
                                HStack(spacing: 7) {
                                    let badge = undoChangeBadge(for: change.kind)
                                    Text(badge.label)
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .foregroundColor(badge.color)
                                        .padding(.horizontal, 5.5)
                                        .padding(.vertical, 1.5)
                                        .background(Capsule().fill(badge.color.opacity(0.13)))
                                        .fixedSize(horizontal: true, vertical: false)

                                    Text((change.path as NSString).lastPathComponent)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundColor(GlassTheme.textPrimary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .help(change.path)

                                    Spacer(minLength: 2)
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4.5)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(GlassTheme.subtlePillFill(scheme).opacity(0.6))
                                )
                            }
                        }
                    }
                    .frame(maxHeight: 140)
                }
            }

            Divider()

            VStack(spacing: 6) {
                Button {
                    guard let checkpoint else { return }
                    isPresented = false
                    store.undoLastRoundInCurrentRoom(preview: checkpoint, includeChatTurn: true)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.uturn.backward.circle.fill")
                            .font(.system(size: 12))
                        Text("撤回文件 + 本轮对话")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(GlassTheme.userBubbleBlue(scheme)))
                }
                .buttonStyle(.plain)
                .disabled(actor == nil || store.isUndoingInCurrentRoom)

                Button {
                    guard let checkpoint else { return }
                    isPresented = false
                    store.undoLastRoundInCurrentRoom(preview: checkpoint)
                } label: {
                    Text("仅撤回文件改动（保留聊天记录）")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(GlassTheme.textPrimary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6.5)
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(GlassTheme.subtlePillFill(scheme))
                        )
                }
                .buttonStyle(.plain)
                .disabled(checkpoint == nil || store.isUndoingInCurrentRoom)

                Text("回退后将自动同步刷新记忆星图与右侧任务摘要。")
                    .font(.system(size: 10))
                    .foregroundColor(GlassTheme.textTertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(12)
        .frame(width: 308)
    }

    private func undoChangeBadge(for kind: WorkspaceHistory.Change.Kind) -> (label: String, color: Color) {
        switch kind {
        case .added:    return ("删除新建", GlassTheme.appleRed)
        case .modified: return ("恢复旧版", GlassTheme.appleBlue)
        case .deleted:  return ("找回已删", GlassTheme.appleGreen)
        }
    }
}
