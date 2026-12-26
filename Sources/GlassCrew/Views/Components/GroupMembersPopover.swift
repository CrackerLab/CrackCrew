import SwiftUI
import GlassCrewCore

struct GroupMembersPopover: View {
    @ObservedObject var store: OrchestratorStore
    @Binding var showFreeInvitableMembers: Bool
    let onAddAgent: () -> Void
    let onEditAgent: (AgentConfig) -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let room = store.currentRoom
        let roomCrew = store.members(in: room)
        let invitable = store.nonMembers(in: room)
        let currentOrchId = store.activeOrchestrator?.id

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("本群成员")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(GlassTheme.textPrimary)
                Spacer()
                Button {
                    store.refreshModelCatalogsInBackground(forceRefresh: true)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(GlassTheme.textTertiary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("刷新本机 CLI 可用模型清单")
                Text("\(roomCrew.count) 位在群")
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundColor(GlassTheme.textTertiary)
            }
            .padding(.horizontal, 10)
            .padding(.top, 6)

            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(spacing: 5) {
                        ForEach(roomCrew) { member in
                        let modelInfo = store.effectiveModelDisplay(for: member)
                        HStack(spacing: 9) {
                            IMessageAvatarCircle(
                                agent: member,
                                isBusy: store.runtimeStates[member.id]?.isBusy == true,
                                isOrchestrator: member.id == currentOrchId,
                                ringColor: .clear,
                                size: 28
                            )

                            VStack(alignment: .leading, spacing: 2.5) {
                                HStack(spacing: 5) {
                                    Text(member.name)
                                        .font(.system(size: 12.5, weight: .medium))
                                        .foregroundColor(GlassTheme.textPrimary)
                                        .lineLimit(1)
                                    if member.id == currentOrchId {
                                        Text("总控")
                                            .font(.system(size: 9.5, weight: .medium))
                                            .foregroundColor(GlassTheme.appleBlue)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Capsule().fill(GlassTheme.appleBlue.opacity(0.14)))
                                    }
                                }

                                // 1-Click Inline Model + Thinking Depth Switcher Pills (flexible truncation so trailing "移出" never gets crushed)
                                HStack(spacing: 5) {
                                    memberModelPickerMenu(for: member, displayLabel: modelInfo.shortLabel)
                                        .layoutPriority(0)
                                    memberEffortPickerMenu(for: member)
                                        .layoutPriority(1)
                                }
                            }
                            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                            if roomCrew.count > 1, let rId = room?.id {
                                Button {
                                    store.removeMember(member.id, from: rId)
                                } label: {
                                    Text("移出")
                                        .font(.system(size: 10.5, weight: .medium))
                                        .foregroundColor(GlassTheme.textSecondary)
                                        .lineLimit(1)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3.5)
                                        .background(Capsule().fill(GlassTheme.subtlePillFill(scheme)))
                                        .contentShape(Capsule())
                                }
                                .buttonStyle(.plain)
                                .fixedSize(horizontal: true, vertical: false)
                                .layoutPriority(2)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                    }

                    if !invitable.isEmpty {
                        let primaryInvitable = invitable.filter { !$0.isFreePoolAgent }
                        let freeInvitable = invitable.filter { $0.isFreePoolAgent }

                        Divider()
                            .padding(.vertical, 4)
                            .padding(.horizontal, 6)

                        if !primaryInvitable.isEmpty {
                            HStack {
                                Text("可邀请加入")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundColor(GlassTheme.textSecondary)
                                Spacer()
                            }
                            .padding(.horizontal, 8)

                            ForEach(primaryInvitable) { candidate in
                                invitableMemberRow(candidate, roomId: room?.id)
                            }
                        }

                        if !freeInvitable.isEmpty {
                            Button {
                                let willExpand = !showFreeInvitableMembers
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                    showFreeInvitableMembers = willExpand
                                }
                                if willExpand {
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                                        withAnimation(.easeOut(duration: 0.24)) {
                                            proxy.scrollTo("groupFreeHeader", anchor: .top)
                                        }
                                    }
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundColor(GlassTheme.textTertiary)
                                        .rotationEffect(.degrees(showFreeInvitableMembers ? 90 : 0))
                                        .frame(width: 10)
                                    Text("免费模型成员")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundColor(GlassTheme.textSecondary)
                                    Text("(\(freeInvitable.count))")
                                        .font(.system(size: 10.5).monospacedDigit())
                                        .foregroundColor(GlassTheme.textTertiary)
                                    Spacer()
                                    Text(showFreeInvitableMembers ? "收起" : "展开")
                                        .font(.system(size: 9.5, weight: .medium))
                                        .foregroundColor(showFreeInvitableMembers ? GlassTheme.textSecondary : GlassTheme.appleGreen)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1.5)
                                        .background(
                                            Capsule().fill(
                                                showFreeInvitableMembers
                                                    ? GlassTheme.subtlePillFill(scheme)
                                                    : GlassTheme.appleGreen.opacity(0.12)
                                            )
                                        )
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
                            .id("groupFreeHeader")

                            if showFreeInvitableMembers {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("按模型标识分组，免费期与计费请以 OpenCode 为准。请勿发送敏感信息。")
                                        .font(.system(size: 9.5))
                                        .foregroundColor(GlassTheme.textTertiary)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                    ForEach(freeInvitable) { candidate in
                                        invitableMemberRow(candidate, roomId: room?.id)
                                    }
                                }
                                .transition(.opacity.combined(with: .move(edge: .top)))
                            }
                        }
                    }
                }
            }
            .frame(maxHeight: 320)
            }

            Divider()
                .padding(.horizontal, 6)

            Button {
                onAddAgent()
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "person.badge.plus")
                        .font(.system(size: 12, weight: .medium))
                    Text("新增 AI 成员到通讯录…")
                        .font(.system(size: 12, weight: .medium))
                    Spacer()
                }
                .foregroundColor(GlassTheme.appleBlue)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
            .padding(.bottom, 4)
        }
        .padding(8)
        .frame(width: 416)
    }

    @ViewBuilder
    private func invitableMemberRow(_ candidate: AgentConfig, roomId: UUID?) -> some View {
        HStack(spacing: 9) {
            IMessageAvatarCircle(
                agent: candidate,
                isBusy: false,
                isOrchestrator: false,
                ringColor: .clear,
                size: 26
            )
            .opacity(0.82)

            VStack(alignment: .leading, spacing: 1) {
                Text(candidate.name)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(GlassTheme.textPrimary)
                    .lineLimit(1)
                Text("@\(candidate.handle) · \(candidate.roleSummary)")
                    .font(.system(size: 10))
                    .foregroundColor(GlassTheme.textTertiary)
                    .lineLimit(1)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            if let rId = roomId {
                Button {
                    store.addMember(candidate.id, to: rId)
                } label: {
                    Text("拉入群")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(GlassTheme.userBubbleBlue(scheme)))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(2)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func memberEffortPickerMenu(for member: AgentConfig) -> some View {
        let levels = store.supportedReasoningEfforts(for: member.driver, modelId: member.modelId)
        if !levels.isEmpty {
            let effortInfo = store.effectiveReasoningEffortDisplay(for: member)
            let isExplicitEmpty = (member.reasoningEffort ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

            Menu {
                Button {
                    store.switchAgentReasoningEffort(agentId: member.id, to: "")
                } label: {
                    let defLabel = effortInfo.isDefault && !effortInfo.rawLevel.isEmpty
                        ? "跟随默认（\(ModelCatalogService.effortDisplayName(effortInfo.rawLevel))）"
                        : "跟随 CLI 默认"
                    if isExplicitEmpty {
                        Label(defLabel, systemImage: "checkmark")
                    } else {
                        Text(defLabel)
                    }
                }

                Divider()

                ForEach(levels, id: \.self) { lvl in
                    Button {
                        store.switchAgentReasoningEffort(agentId: member.id, to: lvl)
                    } label: {
                        let title = ModelCatalogService.effortDisplayName(lvl)
                        if member.reasoningEffort == lvl {
                            Label(title, systemImage: "checkmark")
                        } else {
                            Text(title)
                        }
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "brain")
                        .font(.system(size: 8.5, weight: .medium))
                        .foregroundColor(isExplicitEmpty ? GlassTheme.textTertiary : GlassTheme.appleBlue)
                    Text(effortInfo.shortLabel.replacingOccurrences(of: " (默认)", with: ""))
                        .font(.system(size: 10, weight: isExplicitEmpty ? .regular : .medium))
                        .foregroundColor(isExplicitEmpty ? GlassTheme.textSecondary : GlassTheme.appleBlue)
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 7.5, weight: .semibold))
                        .foregroundColor(GlassTheme.textTertiary)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isExplicitEmpty ? GlassTheme.subtlePillFill(scheme) : GlassTheme.appleBlue.opacity(0.11))
                )
            }
            .menuStyle(.borderlessButton)
            .fixedSize(horizontal: true, vertical: false)
            .help("切换 \(member.name) 思考深度（当前：\(effortInfo.shortLabel)）")
        }
    }

    @ViewBuilder
    private func memberModelPickerMenu(for member: AgentConfig, displayLabel: String) -> some View {
        let options = store.modelOptions(for: member)
        let defaultId = store.defaultModelId(for: member)
        let isExplicitEmpty = member.modelId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let canSwitchModels = member.driver == .agyCLI || member.driver == .codexCLI || options.count > 1

        if !canSwitchModels {
            Text(displayLabel)
                .font(.system(size: 10.5, weight: .regular))
                .foregroundColor(GlassTheme.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 168, alignment: .leading)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(GlassTheme.subtlePillFill(scheme))
                )
                .help("\(member.name) 当前固定使用 \(displayLabel)（已锁定同通道防误切；如需更换请在成员编辑中修改）")
        } else {
            Menu {
                Button {
                    store.switchAgentModel(agentId: member.id, to: "")
                } label: {
                    let defTitle = defaultId.map { "跟随 CLI 默认（\($0)）" } ?? "跟随 CLI 默认"
                    if isExplicitEmpty {
                        Label(defTitle, systemImage: "checkmark")
                    } else {
                        Text(defTitle)
                    }
                }

                if !options.isEmpty {
                    Divider()
                    ForEach(options) { opt in
                        Button {
                            store.switchAgentModel(agentId: member.id, to: opt.id)
                        } label: {
                            if member.modelId == opt.id {
                                Label(store.modelMenuLabel(opt, for: member), systemImage: "checkmark")
                            } else {
                                Text(store.modelMenuLabel(opt, for: member))
                            }
                        }
                    }
                }

                Divider()

                Button("刷新可用模型列表") {
                    store.refreshModelCatalog(for: member.driver, binaryOverride: member.binaryPath, forceRefresh: true)
                }

                Button("自定义模型 ID…") {
                    onEditAgent(member)
                }
            } label: {
                HStack(spacing: 4) {
                    Text(displayLabel)
                        .font(.system(size: 10.5, weight: .regular))
                        .foregroundColor(GlassTheme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 158, alignment: .leading)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundColor(GlassTheme.textTertiary)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(GlassTheme.subtlePillFill(scheme))
                )
            }
            .menuStyle(.borderlessButton)
            .help("点击切换 \(member.name) 当前使用的模型（\(member.driver.shortBadge)）")
        }
    }
}
