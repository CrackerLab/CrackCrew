import SwiftUI
import GlassCrewCore

struct NewTaskCrewPopover: View {
    @ObservedObject var store: OrchestratorStore
    @Binding var customNewTaskIds: Set<String>
    @Binding var showFreeNewTaskMembers: Bool
    let onCreate: ([String]) -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let enabled = store.agents.filter(\.isEnabled)
        let primaryEnabled = enabled.filter { !$0.isFreePoolAgent }
        let freeEnabled = enabled.filter { $0.isFreePoolAgent }
        let selectedFreeCount = freeEnabled.filter { customNewTaskIds.contains($0.id) }.count
        let hasNeon = primaryEnabled.contains(where: { $0.id == "neon" })
        let hasGPT = primaryEnabled.contains(where: { $0.id == "gpt" })
        let hasDeepSeek = primaryEnabled.contains(where: { $0.id == "deepseek" })

        return VStack(alignment: .leading, spacing: 8) {
            Text("按组合快速开群")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(GlassTheme.textSecondary)
                .padding(.horizontal, 8)
                .padding(.top, 4)

            VStack(spacing: 3) {
                presetRow(title: "默认班底", subtitle: "使用设置里的默认成员", ids: store.defaultCrewIds)
                if primaryEnabled.count > 1 {
                    presetRow(title: "主力全员", subtitle: "全部 \(primaryEnabled.count) 位主力成员", ids: primaryEnabled.map(\.id))
                }
                if hasNeon && hasGPT {
                    presetRow(title: "双核审稿", subtitle: "Neon + GPT 6.2", ids: ["neon", "gpt"])
                }
                if hasNeon && hasDeepSeek {
                    presetRow(title: "轻量快跑", subtitle: "Neon + DeepSeek", ids: ["neon", "deepseek"])
                }
            }

            Divider().padding(.horizontal, 6)

            HStack {
                Text("自定义勾选本群成员")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(GlassTheme.textSecondary)
                Spacer()
                if !customNewTaskIds.isEmpty {
                    Button("清空") {
                        customNewTaskIds.removeAll()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5))
                    .foregroundColor(GlassTheme.textTertiary)
                }
            }
            .padding(.horizontal, 8)

            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(spacing: 3) {
                        ForEach(primaryEnabled) { agent in
                            newTaskMemberCheckboxRow(agent)
                        }

                        if !freeEnabled.isEmpty {
                            Button {
                                let willExpand = !showFreeNewTaskMembers
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                    showFreeNewTaskMembers = willExpand
                                }
                                if willExpand {
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                                        withAnimation(.easeOut(duration: 0.24)) {
                                            proxy.scrollTo("newTaskFreeHeader", anchor: .top)
                                        }
                                    }
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundColor(GlassTheme.textTertiary)
                                        .rotationEffect(.degrees(showFreeNewTaskMembers ? 90 : 0))
                                        .frame(width: 10)
                                    Text("免费模型成员（\(freeEnabled.count)）")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundColor(GlassTheme.textSecondary)
                                    Spacer()
                                    if selectedFreeCount > 0 {
                                        Text("已选 \(selectedFreeCount)")
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundColor(GlassTheme.appleBlue)
                                    } else {
                                        Text(showFreeNewTaskMembers ? "收起" : "展开")
                                            .font(.system(size: 10))
                                            .foregroundColor(GlassTheme.textTertiary)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(GlassTheme.subtlePillFill(scheme).opacity(0.65))
                                )
                                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .id("newTaskFreeHeader")

                            if showFreeNewTaskMembers {
                                VStack(spacing: 2) {
                                    ForEach(freeEnabled) { agent in
                                        newTaskMemberCheckboxRow(agent)
                                    }
                                }
                                .transition(.opacity.combined(with: .move(edge: .top)))
                            }
                        }
                    }
                }
                .frame(maxHeight: 230)
            }

            Button {
                let ordered = enabled.map(\.id).filter { customNewTaskIds.contains($0) }
                onCreate(ordered)
            } label: {
                Text(customNewTaskIds.isEmpty ? "请勾选要拉入的成员" : "按所选成员创建（\(customNewTaskIds.count) 位）")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(GlassTheme.userBubbleBlue(scheme)))
            }
            .buttonStyle(.plain)
            .disabled(customNewTaskIds.isEmpty)
            .opacity(customNewTaskIds.isEmpty ? 0.45 : 1.0)
            .padding(.top, 2)
        }
        .padding(10)
        .frame(width: 276)
    }

    @ViewBuilder
    private func newTaskMemberCheckboxRow(_ agent: AgentConfig) -> some View {
        let checked = customNewTaskIds.contains(agent.id)
        Button {
            if checked {
                customNewTaskIds.remove(agent.id)
            } else {
                customNewTaskIds.insert(agent.id)
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 13))
                    .foregroundColor(checked ? GlassTheme.appleBlue : GlassTheme.textTertiary)
                Text(agent.name)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(GlassTheme.textPrimary)
                    .lineLimit(1)
                Text("@\(agent.handle)")
                    .font(.system(size: 10.5))
                    .foregroundColor(GlassTheme.textTertiary)
                    .lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func presetRow(title: String, subtitle: String, ids: [String]) -> some View {
        Button {
            onCreate(ids)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(GlassTheme.textPrimary)
                    Text(subtitle)
                        .font(.system(size: 10.5))
                        .foregroundColor(GlassTheme.textSecondary)
                }
                Spacer()
                Image(systemName: "arrow.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(GlassTheme.textTertiary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(GlassTheme.subtlePillFill(scheme))
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}
