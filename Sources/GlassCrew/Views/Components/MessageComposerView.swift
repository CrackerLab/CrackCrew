import AppKit
import SwiftUI
import GlassCrewCore

@MainActor
final class ComposerDrafts {
    @MainActor final class Draft: ObservableObject, ComposerTextSource {
        weak var coordinator: ComposerTextView.Coordinator?
        // The native editor already draws the glyphs. Keep the actual string current
        // synchronously, but only rebuild the controls when something visible changes.
        private var buffer = ""
        private(set) var hasInput = false
        private(set) var query: String?
        private(set) var caret = ComposerCaret.end
        private var maxCandidateLength: Int?
        @Published var mentionIndex = 0
        @Published var dismissedAt: String?
        @Published var dismissedRejection: UUID?

        var text: String {
            get { buffer }
            set {
                guard !ComposerTextView.identical(newValue, buffer) else { return }
                let attached = coordinator
                let resize = attached?.needsResize(from: buffer, to: newValue, external: true) ?? true
                receive(newValue, needsLayout: resize)
                // Programmatic changes and native edits must agree even inside
                // the same event cycle, before SwiftUI's next update.
                attached?.applyExternalText(measured: true)
            }
        }

        func setCandidateLimit(_ limit: Int) {
            guard limit != maxCandidateLength else { return }
            maxCandidateLength = limit
            let updated = caret.query(in: buffer, limit: limit)
            if updated != query {
                objectWillChange.send()
                query = updated
            }
        }

        func moveCaret(to position: ComposerCaret) {
            guard position != caret else { return }
            caret = position
            let next = position.query(in: buffer, limit: maxCandidateLength)
            if next != query {
                objectWillChange.send()
                query = next
            }
            if dismissedAt != nil { dismissedAt = nil }
            if mentionIndex != 0 { mentionIndex = 0 }
        }

        func receive(_ value: String, needsLayout: Bool, caret: ComposerCaret = .end) {
            let enabled = value.unicodeScalars.contains { !CharacterSet.whitespacesAndNewlines.contains($0) }
            let completion = caret.query(in: value, limit: maxCandidateLength)
            let resetSelection = completion != query && mentionIndex != 0
            if needsLayout || value.isEmpty != buffer.isEmpty || enabled != hasInput
                || completion != query {
                objectWillChange.send()
            }
            self.caret = caret
            buffer = value
            hasInput = enabled
            query = completion
            if dismissedAt != nil { dismissedAt = nil }
            if resetSelection { mentionIndex = 0 }
        }
    }

    private var values: [UUID: Draft] = [:]

    func draft(for roomID: UUID) -> Draft {
        if let current = values[roomID] { return current }
        let created = Draft()
        values[roomID] = created
        return created
    }

    // Fetch when leaving the room, without observing every keystroke in the sidebar.
    func hasDraft(in roomID: UUID) -> Bool { values[roomID]?.hasInput == true }

    var unsentRooms: Set<UUID> {
        Set(values.compactMap { id, draft in
            draft.hasInput || draft.coordinator?.editor?.hasMarkedText() == true ? id : nil
        })
    }

    func keep(_ ids: Set<UUID>) {
        values = values.filter { ids.contains($0.key) }
    }
}

struct MessageComposerView: View {
    @ObservedObject var store: OrchestratorStore
    let roomID: UUID
    @State private var confirmation: ComposerSendReview?
    // Late IME commits keep the original room's draft, even after a switch.
    @ObservedObject var draft: ComposerDrafts.Draft
    private var inputText: String {
        get { draft.text }
        nonmutating set { draft.text = newValue }
    }
    @Binding var showPermissionPopover: Bool
    let activeOrchestratorName: String
    @Environment(\.colorScheme) private var scheme

    // Resolve the tone before the glass material applies its own vibrancy.
    // Semantic secondary ink can otherwise disappear in the opposite appearance.
    private var controlInk: Color { Color(white: scheme == .dark ? 0.83 : 0.28) }
    private var hasInput: Bool { draft.hasInput }

    private var candidateLimit: Int {
        // The number of bytes is a conservative upper bound for the scalar count.
        // Keep headroom for canonical equivalence and very long custom names.
        store.currentRoomMembers.reduce(64) {
            max($0, $1.handle.lowercased().utf8.count, $1.name.lowercased().utf8.count)
        }
    }

    private var activeMentionQuery: String? {
        if draft.dismissedAt == inputText { return nil }
        return draft.query
    }

    private var mentionCandidates: [AgentConfig] {
        guard let q = activeMentionQuery else { return [] }
        return ComposerMentions.candidates(in: store.currentRoomMembers, matching: q)
    }

    var body: some View {
        let mentionCandidates = self.mentionCandidates
        let hasInput = self.hasInput
        let work = store.workStatus(in: roomID)
        let hold = store.inputHoldReason(in: roomID)
        let needsMember = store.currentRoomMembers.isEmpty
        let canSend = hasInput && hold == nil && store.canModifyData && !needsMember
        let contextMetrics = store.currentRoomContextMetrics
        let showContextPill = contextMetrics.shouldSurfaceHint || store.isCompressingContext

        return VStack(alignment: .leading, spacing: 8) {
            if let rejection = store.latestCodexRejection, rejection.roomID == roomID,
               rejection.id != draft.dismissedRejection, store.blockedCodexMember == nil {
                CodexRecoveryView(store: store, failure: rejection, draft: draft)
            }
            // Implicit Context Compression Micro-Pill: 0px hidden on short chats; surfaces only when context grows heavy
            if showContextPill && mentionCandidates.isEmpty {
                HStack {
                    Spacer()
                    CompressionButton(store: store) {
                        HStack(spacing: 6) {
                            if store.isCompressingContext {
                                ProgressView()
                                    .controlSize(.mini)
                                    .scaleEffect(0.75)
                                Text("正在压缩上下文…")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundColor(GlassTheme.textSecondary)
                            } else {
                                Image(systemName: "arrow.trianglehead.2.clockwise.rotate.90")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundColor(GlassTheme.textSecondary)
                                Text("上下文约 \(contextMetrics.formattedTokens)")
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundColor(GlassTheme.textSecondary)
                                Text("·")
                                    .foregroundColor(GlassTheme.textTertiary)
                                Text("预览压缩")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundColor(GlassTheme.appleBlue)
                            }
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .liquidGlassCapsule(interactive: true)
                    }
                    .buttonStyle(.plain)
                    .disabled(store.isCompressingContext)
                    .help("将历史对话总结写入 notes/BRIEF.md 并重置各成员长会话")
                }
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            if !mentionCandidates.isEmpty {
                Group {
                    if mentionCandidates.count <= 4 {
                        mentionRows(mentionCandidates)
                    } else {
                        ScrollViewReader { proxy in
                            ScrollView {
                                mentionRows(mentionCandidates)
                                    .padding(.trailing, 6)
                            }
                            .frame(height: 142)
                            .onChange(of: draft.mentionIndex, initial: true) { _, index in
                                proxy.scrollTo(index)
                            }
                            .onChange(of: draft.query) { _, _ in
                                proxy.scrollTo(0, anchor: .top)
                            }
                        }
                    }
                }
                .padding(6)
                .frame(maxWidth: 460)
                .liquidGlassCard(cornerRadius: 16, interactive: false)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            HStack(alignment: .bottom, spacing: 8) {
                Button {
                    pickFilesToAttach()
                } label: {
                    Image(systemName: "paperclip")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(controlInk)
                        .frame(width: 32, height: 32)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("添加参考文件")
                .help("添加参考文件到当前任务共享区")

                let prompt = needsMember ? "可以先写草稿，添加成员后再发送" : "发给「\(activeOrchestratorName)」，或用 @ 指定成员"
                ComposerTextView(text: $draft.text, placeholder: prompt,
                                 source: draft,
                                 command: handleEditorCommand)
                    .overlay(alignment: .topLeading) {
                        if inputText.isEmpty {
                            Text(prompt)
                                .font(.system(size: 13.5))
                                .foregroundStyle(Color(white: scheme == .dark ? 0.68 : 0.42))
                                .lineLimit(1)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)

                if work.isActive {
                    StopWorkButton(store: store, roomID: roomID, work: work)
                        .transition(.scale(scale: 0.9).combined(with: .opacity))
                }

                // Subtle 3-Tier Sandbox & Permission Mode Pill (Safe / Auto / Turbo)
                Button {
                    showPermissionPopover.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: store.permissionMode.iconName)
                            .font(.system(size: 10.5, weight: .medium))
                        Text(store.permissionMode.shortTitle)
                            .font(.system(size: 11, weight: .medium))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                            .opacity(0.65)
                    }
                    .foregroundStyle(store.permissionMode == .safe ? controlInk : PermissionModePopover.tint(for: store.permissionMode))
                    .padding(.horizontal, 9)
                    .frame(height: 28)
                    .background(
                        Capsule().fill(
                            store.permissionMode == .turbo
                                ? GlassTheme.appleOrange.opacity(scheme == .dark ? 0.16 : 0.12)
                                : GlassTheme.subtlePillFill(scheme)
                        )
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .padding(.bottom, 2)
                .accessibilityLabel("当前权限为\(store.permissionMode.shortTitle)，更改权限")
                .help("切换执行权限与安全沙盒（\(store.permissionMode.badgeSubtitle)）")
                .popover(isPresented: $showPermissionPopover, arrowEdge: .top) {
                    PermissionModePopover(selectedMode: store.permissionMode) { mode in
                        store.selectPermissionMode(mode)
                        showPermissionPopover = false
                    }
                }

                Button {
                    submitInput()
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(!canSend ? controlInk.opacity(0.6) : .white)
                        .frame(width: 30, height: 30)
                        .background(
                            Circle().fill(
                                !canSend
                                    ? GlassTheme.subtlePillFill(scheme)
                                    : GlassTheme.userBubbleBlue(scheme)
                            )
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(work.isActive ? "加入队列" : "发送消息")
                .help(hold ?? (needsMember ? "请先添加或启用一位成员" : (work.isActive ? "加入队列，当前请求结束后按顺序发送" : "发送消息")))
                .disabled(!canSend)
                .padding(.bottom, 1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .liquidGlassCard(cornerRadius: 24, interactive: false)
            .allowsWindowActivationEvents()
        }
        .frame(maxWidth: 920)
        .frame(maxWidth: .infinity)
        .alert(confirmation?.title ?? "确认发送", isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
        ), presenting: confirmation) { request in
            Button("返回", role: .cancel) {}
            Button(request.action) {
                guard request.isCurrent(in: store, draft: draft) else {
                    store.showToast("问题、草稿或发送设置已变化，请重新核对。")
                    return
                }
                sendDraft()
            }
        } message: { request in
            Text(request.detail)
        }
        .animation(.spring(response: 0.24, dampingFraction: 0.86), value: mentionCandidates.count)
        .onChange(of: candidateLimit, initial: true) { _, limit in
            draft.setCandidateLimit(limit)
        }
        .onChange(of: mentionCandidates.count) { _, count in
            if draft.mentionIndex != 0 && draft.mentionIndex >= count { draft.mentionIndex = 0 }
        }
    }

    private func mentionRows(_ candidates: [AgentConfig]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(candidates.enumerated()), id: \.element.id) { idx, agent in
                let isHighlighted = idx == min(draft.mentionIndex, candidates.count - 1)
                Button {
                    insertMention(agent)
                } label: {
                    HStack(spacing: 9) {
                        ModelBrandAvatarView(agent: agent, fallbackName: agent.name, size: 20)

                        Text(agent.name)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundColor(GlassTheme.textPrimary)

                        Text("@\(agent.handle)")
                            .font(.system(size: 11.5))
                            .foregroundColor(GlassTheme.detailText(scheme))

                        Spacer(minLength: 10)

                        Text(agent.roleSummary)
                            .font(.system(size: 11))
                            .foregroundColor(GlassTheme.detailText(scheme))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(isHighlighted ? GlassTheme.sidebarRowSelectedFill(scheme) : Color.clear)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isHighlighted ? .isSelected : [])
                .id(idx)
                .onHover { hovering in
                    if hovering && candidates.count <= 4 { draft.mentionIndex = idx }
                }
            }
        }
    }

    private func handleEditorCommand(_ command: ComposerTextView.Command) -> Bool {
        guard store.currentRoom?.id == roomID else { return false }
        let candidates = mentionCandidates
        if candidates.isEmpty {
            guard command == .submit else { return false }
            submitInput()
            return true
        }
        switch command {
        case .up: draft.mentionIndex = (draft.mentionIndex - 1 + candidates.count) % candidates.count
        case .down: draft.mentionIndex = (draft.mentionIndex + 1) % candidates.count
        case .dismiss: draft.dismissedAt = inputText
        case .submit, .acceptMention:
            insertMention(candidates[min(max(0, draft.mentionIndex), candidates.count - 1)])
        }
        return true
    }

    private func submitInput() {
        guard store.currentRoom?.id == roomID, hasInput, draft.coordinator?.editor?.hasMarkedText() != true else { return }
        if let hold = store.inputHoldReason(in: roomID) {
            store.showToast(hold + "。草稿已保留。")
            return
        }
        if let review = ComposerSendReview(store: store, text: inputText) {
            confirmation = review
            return
        }
        sendDraft()
    }

    private func sendDraft() {
        guard store.currentRoom?.id == roomID, draft.coordinator?.editor?.hasMarkedText() != true,
              store.sendUserMessage(inputText) else { return }
        inputText = ""
        draft.dismissedAt = nil
        draft.mentionIndex = 0
    }

    private func insertMention(_ agent: AgentConfig) {
        guard store.currentRoom?.id == roomID, mentionCandidates.contains(agent) else { return }
        draft.completeMention(with: agent.handle)
    }

    private func pickFilesToAttach() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.prompt = "共享给群内 AI"
        if panel.runModal() == .OK {
            store.attachFiles(panel.urls, roomId: roomID)
        }
    }
}

/// One confirmation for both fan-out and replacing unanswered questions.
/// Re-read the roster and permission at the click, since a sheet can outlive a turn.
@MainActor
struct ComposerSendReview {
    private let roomID: UUID
    private let text: String
    private let recipients: [AgentConfig]
    private let leader: AgentConfig?
    private let permission: ExecutionPermissionMode
    private let pending: Set<UUID>
    private let broadcast: Bool

    init?(store: OrchestratorStore, text: String) {
        guard let room = store.currentRoom else { return nil }
        let crew = store.currentRoomMembers
        let all = crew.count > 1 && MessageSyntax.requestsBroadcast(text)
        let ids = room.openDecisionIDs
        guard all || !ids.isEmpty else { return nil }
        roomID = room.id
        self.text = text
        recipients = crew
        leader = store.activeOrchestrator
        permission = store.permissionMode
        pending = ids
        broadcast = all
    }

    var title: String { pending.isEmpty ? "确认发送给本群全体成员？" : "还有 \(pending.count) 个问题等你决定" }
    var action: String { broadcast ? "发送给 \(recipients.count) 位成员" : "继续发送" }
    var detail: String {
        var parts: [String] = []
        if !pending.isEmpty {
            parts.append("收到首位成员的成功回复后，之前的待答问题会关闭，未发送的选项和备注会清除。返回可先处理这些问题。")
        }
        if broadcast {
            let names = recipients.map { "@\($0.handle)" }.joined(separator: "、")
            parts.append("收件人共 \(recipients.count) 位，\(names)。每位成员都可能消耗模型额度。")
        }
        return parts.joined(separator: "\n\n")
    }

    func isCurrent(in store: OrchestratorStore, draft: ComposerDrafts.Draft) -> Bool {
        guard let room = store.currentRoom else { return false }
        return room.id == roomID && room.openDecisionIDs == pending
            && store.permissionMode == permission && store.currentRoomMembers == recipients
            && leader == store.activeOrchestrator && ComposerTextView.identical(text, draft.text)
            && draft.coordinator?.editor?.hasMarkedText() != true
    }
}
