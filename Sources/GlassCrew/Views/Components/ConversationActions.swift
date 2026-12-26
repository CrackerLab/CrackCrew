import SwiftUI
import GlassCrewCore

private struct RecoveryDraftKey: EnvironmentKey {
    static let defaultValue: ComposerDrafts.Draft? = nil
}

extension EnvironmentValues {
    var recoveryDraft: ComposerDrafts.Draft? {
        get { self[RecoveryDraftKey.self] }
        set { self[RecoveryDraftKey.self] = newValue }
    }
}

extension ComposerDrafts.Draft {
    var acceptsRecovery: Bool {
        text.isEmpty && coordinator?.editor?.hasMarkedText() != true
    }

    /// Restore the characters only. A selection, a previous permission or a
    /// particular recipient must never act as a second send.
    @discardableResult
    func recover(_ messageID: UUID, roomID: UUID, from store: OrchestratorStore) -> Bool {
        guard let value = store.recoverableText(roomID: roomID, messageID: messageID) else {
            store.showToast("消息状态已变化，请重新查看。")
            return false
        }
        guard acceptsRecovery else {
            store.showToast("输入框已有草稿，请先清空或保存。原消息仍可取回。")
            return false
        }
        text = value
        store.showToast("已填回输入框。请核对收件人和权限后再发送。")
        return true
    }
}

struct RecoverTextButton: View {
    let store: OrchestratorStore
    let roomID: UUID
    let messageID: UUID
    @Environment(\.recoveryDraft) private var draft

    var body: some View {
        if let draft {
            Button {
                draft.recover(messageID, roomID: roomID, from: store)
            } label: {
                Label("取回文字", systemImage: "arrow.uturn.backward")
            }
            .font(.caption)
            .buttonStyle(.link)
            .help("只填入空白输入框。停止或出错前，成员可能已经执行了部分操作。")
        }
    }
}

struct StopWorkButton: View {
    let store: OrchestratorStore
    let roomID: UUID
    let work: RoomWorkStatus

    private struct StopRequest: Identifiable {
        let id = UUID()
        let state: RoomWorkStatus
    }
    @State private var request: StopRequest?
    @Environment(\.colorScheme) private var scheme

    private func stopAll(_ expected: RoomWorkStatus) {
        if !store.stopRoomWork(roomID: roomID, expected: expected) {
            store.showToast("任务状态已变化，没有停止新的请求。")
        }
    }

    var body: some View {
        Button {
            if work.waiting.isEmpty {
                stopAll(work)
            } else {
                request = StopRequest(state: work)
            }
        } label: { stopLabel }
        .buttonStyle(.plain)
        .disabled(work.isStopping && work.waiting.isEmpty)
        .padding(.bottom, 2)
        .accessibilityLabel(work.waiting.isEmpty ? "停止" : "选择停止范围")
        .help(work.waiting.isEmpty ? "停止本任务正在执行的请求和接力" : "选择停止范围，单条撤回请点排队消息。")
        .popover(item: $request, arrowEdge: .top) { request in
            StopOptions(work: request.state, stopCurrent: { id in
                self.request = nil
                if !store.stopTurn(roomID: roomID, runningID: id) {
                    store.showToast("这轮已结束，没有停止新的请求。")
                }
            }, stopAll: {
                self.request = nil
                stopAll(request.state)
            })
        }
        .onChange(of: work) { _, _ in request = nil }
    }

    private var stopLabel: some View {
        HStack(spacing: 4) {
            Image(systemName: "stop.fill").font(.system(size: 9))
            Text(work.isStopping && work.waiting.isEmpty ? "停止中" : "停止")
                .font(.system(size: 11.5, weight: .medium))
            if !work.waiting.isEmpty {
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
            }
        }
        .foregroundColor(GlassTheme.errorTextColor(scheme))
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .background(Capsule().fill(GlassTheme.appleRed.opacity(0.14)))
        .overlay(Capsule().strokeBorder(GlassTheme.appleRed.opacity(0.26), lineWidth: 0.5)
            .allowsHitTesting(false))
        .contentShape(Capsule())
        .fixedSize()
    }
}

struct StopOptions: View {
    let work: RoomWorkStatus
    let stopCurrent: (UUID) -> Void
    let stopAll: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let id = work.runningID, !work.isStopping {
                option("只停本轮", "接下来 \(work.waiting.count) 条消息仍会发送", "stop.circle", .primary) {
                    stopCurrent(id)
                }
                Divider()
            }
            option("全部停止", "同时撤回本任务的 \(work.waiting.count) 条排队消息", "stop.circle.fill", GlassTheme.appleRed, action: stopAll)
        }
        .padding(9)
        .frame(width: 246)
    }

    private func option(_ title: String, _ hint: String, _ symbol: String, _ color: Color,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.title3).foregroundStyle(color)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.headline).foregroundStyle(color)
                    Text(hint).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// No per-character observation here. The two buttons appear only when there
/// is something to resolve, including cards outside the loaded history page.
struct ConversationActions: View {
    @ObservedObject var store: OrchestratorStore
    let roomID: UUID
    let draft: ComposerDrafts.Draft
    let decisions: DecisionDrafts
    @State private var panel: Panel?
    @Environment(\.colorScheme) private var scheme

    enum Panel: String, Identifiable {
        case queue = "排队消息"
        case questions = "等你决定"
        var id: String { rawValue }
    }

    var body: some View {
        let waiting = store.workStatus(in: roomID).waiting.count
        let count = store.currentRoom?.openDecisions.count ?? 0
        let hold = store.inputHoldReason(in: roomID)
        if waiting > 0 || count > 0 || hold != nil {
            HStack(spacing: 8) {
                if count > 0 {
                    entry(.questions, "等你决定 \(count)", "bubble.left.and.exclamationmark.bubble.right")
                }
                if waiting > 0 {
                    entry(.queue, "排队中 \(waiting)", "text.line.first.and.arrowtriangle.forward")
                }
                if let hold {
                    Label(hold, systemImage: "clock")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .help(hold)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: 920)
            .frame(maxWidth: .infinity)
            .onDisappear { panel = nil }
            .sheet(item: $panel) { selected in
                ConversationWorkSheet(store: store, roomID: roomID, draft: draft, decisions: decisions, panel: selected)
            }
            .onChange(of: waiting) { _, number in
                if number == 0 && panel == .queue { panel = nil }
            }
            .onChange(of: count) { _, number in
                if number == 0 && panel == .questions { panel = nil }
            }
        }
    }

    private func entry(_ panel: Panel, _ name: String, _ icon: String) -> some View {
        Button {
            self.panel = panel
        } label: {
            HStack(spacing: 6) {
                Label(name, systemImage: icon)
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(GlassTheme.actionText(scheme))
            .padding(.vertical, 6)
            .padding(.horizontal, 11)
            .background(GlassTheme.appleBlue.opacity(0.09), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(panel == .questions ? "查看本任务的全部待答问题" : "查看收件人、撤回或取回编辑")
    }
}

struct ConversationWorkSheet: View {
    @ObservedObject var store: OrchestratorStore
    let roomID: UUID
    @ObservedObject var draft: ComposerDrafts.Draft
    let decisions: DecisionDrafts
    let panel: ConversationActions.Panel
    @Environment(\.dismiss) private var dismiss
    @State private var notice: String?
    @State private var previewID: UUID?
    @State private var returnID: UUID?

    var body: some View {
        let messages = store.currentRoom?.id == roomID
            ? (panel == .queue ? store.queuedRequests(in: roomID) : store.currentRoom?.openDecisions ?? []) : []
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(previewID == nil ? panel.rawValue : "核对排队消息").font(.title2.bold())
                if previewID == nil {
                    Text("\(messages.count)").font(.title3.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer()
                Button(previewID == nil ? "完成" : "返回队列") {
                    if previewID != nil { previewID = nil }
                    else { dismiss() }
                }
                .keyboardShortcut(.cancelAction)
            }
            if previewID != nil {
                Text("查看时队列仍会继续。消息开始执行后无法撤回。")
                    .font(.callout).foregroundStyle(.secondary)
            } else if panel == .queue {
                Text(draft.acceptsRecovery
                     ? "按顺序发送。撤回后保留原消息，取回编辑会把文字放回输入框。"
                     : "输入框已有草稿。可以先撤回，稍后再从原消息取回文字。")
                    .font(.callout).foregroundStyle(.secondary)
            } else if store.isRoomBusy(roomID) {
                Text("可以先选好或写下备注，等任务结束再发送。").font(.callout).foregroundStyle(.secondary)
            }
            Divider()
            if let previewID {
                if let request = messages.first(where: { $0.id == previewID }) {
                    preview(request).id(previewID)
                } else {
                    // A dispatch can remove one row while other requests remain.
                    // Never reuse its position to act on the next message.
                    ContentUnavailableView("这条消息已离开队列", systemImage: "clock.arrow.circlepath",
                                           description: Text("请在对话中查看进度。"))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                messageList(messages)
            }
            if let notice {
                Text(verbatim: notice).font(.callout).foregroundStyle(.secondary).lineLimit(3)
            }
        }
        .padding(20)
        .frame(width: 560, height: 460)
        // Do not show an old toast (for example, a prior permission change)
        // as feedback for an unrelated queue or decision sheet.
        .onReceive(store.$toastMessage.dropFirst()) { notice = $0 }
        .onChange(of: messages.isEmpty, initial: true) { _, empty in
            if empty { dismiss() }
        }
    }

    private func messageList(_ messages: [ChatMessage]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(messages) { message in
                        if panel == .queue {
                            queueRow(message)
                        } else if let decision = message.decision {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(verbatim: message.senderName).font(.headline)
                                ReplyDecisionCard(store: store, roomID: roomID, replyID: message.id,
                                                  authorID: message.agentId, decision: decision,
                                                  draft: decisions.draft(in: roomID, for: message.id))
                            }
                        }
                    }
                }
                .padding(.trailing, 8)
                .padding(.vertical, 4)
            }
            .onAppear {
                if let returnID, messages.contains(where: { $0.id == returnID }) {
                    proxy.scrollTo(returnID, anchor: .center)
                }
                returnID = nil
            }
        }
    }

    private func preview(_ message: ChatMessage) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(verbatim: message.deliverySummary ?? "等待发送")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    // Preserve the original punctuation, markup and newlines.
                    LongMessageText(value: AttributedString(message.content),
                                    typography: MessageTypography(), lineSpacing: 3)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 10)
                .padding(.vertical, 3)
            }
            Divider()
            queueControls(message, reviewing: true)
        }
    }

    private func queueRow(_ message: ChatMessage) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(verbatim: message.deliverySummary ?? "等待发送")
                .font(.caption).foregroundStyle(.secondary).lineLimit(3)
            Text(verbatim: String(message.content.prefix(512)))
                .lineLimit(5).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            queueControls(message, reviewing: false)
            Divider()
        }
    }

    private func queueControls(_ message: ChatMessage, reviewing: Bool) -> some View {
        HStack {
            Text(message.timestamp, style: .time).font(.caption).foregroundStyle(.secondary)
            if !reviewing {
                Button("核对全文") {
                    returnID = message.id
                    previewID = message.id
                }
                .buttonStyle(.link)
                .help("查看完整收件人和原始内容。排队仍会继续。")
            }
            Spacer()
            Button("撤回") { withdraw(message, edit: false) }
            if message.decisionReplyTo == nil {
                Button("取回编辑") { withdraw(message, edit: true) }
                    .disabled(!draft.acceptsRecovery)
            }
        }
    }

    private func withdraw(_ message: ChatMessage, edit: Bool) {
        guard !edit || draft.acceptsRecovery else { return }
        guard store.withdrawQueuedRequest(roomID: roomID, messageID: message.id) else {
            store.showToast("消息已开始执行或状态已变化，没有撤回。")
            return
        }
        previewID = nil
        returnID = nil
        if edit && draft.recover(message.id, roomID: roomID, from: store) {
            dismiss()
        }
    }
}
