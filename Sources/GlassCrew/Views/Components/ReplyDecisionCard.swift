import SwiftUI
import GlassCrewCore

/// In-memory, window-local drafts. A write confirmation is deliberately not a draft.
@MainActor @Observable
final class DecisionDraft {
    // Both the inline card and the overview can edit this draft. Every edit
    // invalidates the grant even if a value is then changed back.
    private(set) var revision: UInt64 = 0
    var choice: Int? { didSet { if choice != oldValue { revision &+= 1 } } }
    var recipientID: String? { didSet { if recipientID != oldValue { revision &+= 1 } } }
    var note = "" { didSet { if !ComposerTextView.identical(oldValue, note) { revision &+= 1 } } }
    var folded = false { didSet { if folded != oldValue { revision &+= 1 } } }

    var hasInput: Bool {
        choice != nil || !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

@MainActor
final class DecisionDrafts {
    private var entries: [UUID: [UUID: DecisionDraft]] = [:]

    func draft(in room: UUID, for reply: UUID) -> DecisionDraft {
        if let current = entries[room]?[reply] { return current }
        let created = DecisionDraft()
        entries[room, default: [:]][reply] = created
        return created
    }

    func keep(_ pending: Set<UUID>, in room: UUID) {
        guard let existing = entries[room] else { return }
        entries[room] = pending.isEmpty ? nil : existing.filter { pending.contains($0.key) }
    }

    func hasDraft(in room: TaskRoom) -> Bool {
        guard let drafts = entries[room.id], !drafts.isEmpty else { return false }
        let pending = room.openDecisionIDs
        return drafts.contains { pending.contains($0.key) && $0.value.hasInput }
    }

    func unsentRooms(in rooms: [TaskRoom]) -> Set<UUID> {
        Set(rooms.compactMap { hasDraft(in: $0) ? $0.id : nil })
    }

    func keepRooms(_ ids: Set<UUID>) {
        entries = entries.filter { ids.contains($0.key) }
    }
}

struct ReplyDecisionCard: View {
    @ObservedObject var store: OrchestratorStore
    let roomID: UUID
    let replyID: UUID
    let authorID: String?
    let decision: ReplyDecision

    @Bindable var draft: DecisionDraft
    @State private var approvedRevision: UInt64?
    @State private var confirmSkip = false
    @Environment(\.colorScheme) private var scheme

    private var accent: Color { GlassTheme.appleBlue }

    var body: some View {
        let roster = store.currentRoomMembers
        let target = roster.first { $0.id == (draft.recipientID ?? authorID) }
        let busy = store.isRoomBusy(roomID)
        // With a long account name, a clipped menu and a clipped send button can both
        // hide the distinguishing suffix. Preserve the whole address before sending.
        let longHandle = (target?.handle.utf8.count ?? 0) > 12
        let supportsWrite = target != nil && target?.driver != .openAIAPI && store.permissionMode != .safe
            && !decision.declinesWrite(for: draft.choice)
        let write = approvedRevision == draft.revision && supportsWrite && !busy
        let extra = draft.note.trimmingCharacters(in: .whitespacesAndNewlines)
        let requiresConsent = decision.requiresWriteConsent(for: draft.choice)
        let canSend = !busy && target != nil && store.canModifyData && store.selectedRoomId == roomID
            && (draft.choice != nil || !extra.isEmpty) && extra.utf8.count <= 12_000 && extra.count <= 2_000 && (!requiresConsent || (supportsWrite && write))
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 6) {
                Image(systemName: "person.crop.circle.badge.questionmark")
                    .foregroundColor(accent)
                Text("等你决定").font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 8)
                if draft.folded {
                    Button("跳过") {
                        if draft.hasInput {
                            confirmSkip = true
                        } else {
                            store.dismissDecision(roomID: roomID, replyID: replyID)
                        }
                    }
                        .buttonStyle(.plain)
                        .font(.system(size: 11.5))
                        .foregroundStyle(GlassTheme.textSecondary)
                        .disabled(busy)
                        .help("保留原消息，关闭这一张卡片，不调用模型。")
                }
                Button(draft.folded ? "展开选项" : "稍后处理") {
                    draft.folded.toggle()
                    approvedRevision = nil
                }
                .buttonStyle(.link)
                .font(.system(size: 11.5))
            }
            if draft.folded {
                Text(verbatim: decision.question)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            } else {
                Text(verbatim: decision.question)
                    .font(.system(size: 14, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(decision.options.indices, id: \.self) { index in
                        let selected = draft.choice == index
                        Button {
                            draft.choice = selected ? nil : index
                            approvedRevision = nil
                            let option = decision.options[index]
                            let mentionsSomeone = option.contains("@") || option.contains("＠")
                            // An unknown or ambiguous handoff must be resolved manually.
                            draft.recipientID = selected || !mentionsSomeone ? nil :
                                (decision.suggestedRecipient(for: index, in: roster) ?? "")
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selected ? accent : GlassTheme.textTertiary)
                                    .accessibilityHidden(true)
                                Text(verbatim: decision.optionLabel(at: index))
                                    .fixedSize(horizontal: false, vertical: true)
                                    .multilineTextAlignment(.leading)
                                    .foregroundStyle(GlassTheme.textPrimary)
                                Spacer(minLength: 0)
                            }
                            .font(.system(size: 13))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(selected ? accent.opacity(0.11) : GlassTheme.subtlePillFill(scheme))
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityValue(selected ? "已选择" : "未选择")
                    }
                }
                TextField("补充要求，或直接写你的决定", text: $draft.note, axis: .vertical)
                    .lineLimit(1...5)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 13))
                if extra.utf8.count > 12_000 || extra.count > 2_000 {
                    Text("请将补充要求缩短至 2,000 字以内。").foregroundColor(GlassTheme.appleRed)
                }
                Divider()
                HStack(spacing: 5) {
                    Text("本轮交给").foregroundColor(GlassTheme.textSecondary)
                    Menu {
                        ForEach(roster) { member in
                            Button {
                                draft.recipientID = member.id
                                approvedRevision = nil
                            } label: {
                                if target?.id == member.id {
                                    Label("\(member.name)  @\(member.handle)", systemImage: "checkmark")
                                } else {
                                    Text(verbatim: "\(member.name)  @\(member.handle)")
                                }
                            }
                        }
                    } label: {
                        Text(target.map { longHandle ? $0.name : "\($0.name)  @\($0.handle)" } ?? "请选择本群成员")
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .menuStyle(.borderlessButton)
                    .help(target.map { "\($0.name)  @\($0.handle)" } ?? "请选择本群成员")
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 270, alignment: .leading)
                    Spacer(minLength: 0)
                }
                if let target, longHandle {
                    Text(verbatim: "@\(target.handle)")
                        .font(.system(size: 11.5, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if target == nil {
                    Text(roster.isEmpty ? "本群暂无可用成员，请先启用或邀请成员。" : "请手动选择一位可用成员，本轮只发给该成员。")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if supportsWrite {
                    Toggle("仅允许这一次写入任务目录", isOn: Binding(
                        get: { write },
                        set: { approvedRevision = $0 ? draft.revision : nil }
                    ))
                        .toggleStyle(.checkbox)
                        .disabled(busy)
                        .help("不会修改全局权限，也不会授权下一位成员。")
                }
                if requiresConsent && !write && target != nil && !busy {
                    Text(supportsWrite ? "这个选项需要写入，请先确认本轮权限。" :
                            (store.permissionMode == .safe ? "安全模式只读。如需写入，请在输入栏改为自动后，再单独确认本轮权限。" : "该成员不能写入任务目录，请更换成员或选项。"))
                        .foregroundStyle(GlassTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 6) {
                    Label(busy ? "等待当前任务结束" : (supportsWrite && write ? "仅本轮可写" : "本轮只读"),
                          systemImage: supportsWrite && write ? "folder" : "lock")
                        .foregroundColor(GlassTheme.textSecondary)
                        .font(.system(size: 11.5))
                    Spacer(minLength: 6)
                    Button {
                        guard let target, !write || approvedRevision == draft.revision else { return }
                        approvedRevision = nil
                        _ = store.answerDecision(roomID: roomID, replyID: replyID, expected: decision, recipient: target,
                                                 choice: draft.choice, note: draft.note, allowWorkspaceWrite: write)
                    } label: {
                        Text(target.map { longHandle ? "发送决定" : "发送给 @\($0.handle)" } ?? "发送决定").lineLimit(1)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(accent)
                    .disabled(!canSend)
                    .help("只发给这一位成员，不自动接力。原输入框草稿保持不变。")
                }
            }
        }
        .font(.system(size: 12))
        .padding(14)
        .frame(maxWidth: 515, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 17, style: .continuous)
            .fill(accent.opacity(scheme == .dark ? 0.09 : 0.035)))
        .overlay(RoundedRectangle(cornerRadius: 17, style: .continuous)
            .strokeBorder(accent.opacity(0.20), lineWidth: 0.8).allowsHitTesting(false))
        .onChange(of: store.permissionMode) { _, _ in approvedRevision = nil }
        .onChange(of: target) { _, _ in approvedRevision = nil }
        .onChange(of: busy) { _, _ in approvedRevision = nil }
        .onDisappear { approvedRevision = nil }
        .alert("跳过并丢弃这条答复？", isPresented: $confirmSkip) {
            Button("保留", role: .cancel) {}
            Button("跳过并丢弃", role: .destructive) {
                store.dismissDecision(roomID: roomID, replyID: replyID)
            }
        } message: {
            Text("这张卡片的选择和备注会清除。原消息会保留，不会调用模型。")
        }
    }
}
