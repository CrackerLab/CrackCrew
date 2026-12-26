import SwiftUI
import GlassCrewCore

/// Version hints belong to the selected member. Switching one member must
/// not change other members' paths or a shared model catalog.
struct CodexStatusView: View {
    @ObservedObject var store: OrchestratorStore
    let agent: AgentConfig
    var editing = false
    var composer = false

    var body: some View {
        let status = store.codexReadiness(for: agent)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if composer {
                    Text("@\(agent.handle) 未发送").fontWeight(.semibold)
                }
                Image(systemName: status?.issue == nil ? "terminal" : "exclamationmark.triangle")
                    .foregroundStyle(status?.issue == nil ? Color.secondary : Color.orange)
                    .accessibilityHidden(true)
                Text(status?.summary ?? "Codex CLI")
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .help(status?.path ?? "本地版本检查不会调用模型。")
                Spacer(minLength: 4)
                Button(store.isCheckingCodex ? "正在检测…" : "重新检测") { store.recheckCodex(including: agent.binaryPath) }
                    .disabled(store.isCheckingCodex)
                    .help("重新读取本机 Codex CLI 版本、配置与模型缓存，不发送对话。")
                if composer {
                    Button { store.dismissCodexWarning() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("关闭提醒")
                }
            }
            if let status, let issue = status.conciseIssue {
                Text(issue).fixedSize(horizontal: false, vertical: true)
                if !editing {
                    HStack(spacing: 12) {
                        if status.canUseAutomatic {
                            Button("改用自动探测") { store.useAutomaticCodex(for: agent) }
                        }
                        if !status.alternatives.isEmpty {
                            Menu("切换成员模型") {
                                ForEach(status.alternatives, id: \.self) { model in
                                    Button(store.friendlyModelLabel(for: model, driver: .codexCLI)) {
                                        store.switchAgentModel(agentId: agent.id, to: model)
                                    }
                                }
                            }
                            .fixedSize()
                            .menuStyle(.borderlessButton)
                        }
                        if !status.canUseAutomatic && !status.pinned && status.version != nil {
                            Text("更新 CLI 后可重新检测")
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if status.canUseAutomatic || !status.alternatives.isEmpty {
                        Text("切换将重置该成员在各任务的 CLI 会话，保留聊天记录。")
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .font(.system(size: composer ? 12.5 : 11.5))
        .buttonStyle(.link)
        .controlSize(.small)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct CodexRecoveryView: View {
    let store: OrchestratorStore
    let failure: CodexRejection
    @ObservedObject var draft: ComposerDrafts.Draft

    var body: some View {
        let status = failure.current
        let name = failure.rejectedModel.isEmpty ? "所选模型" : failure.rejectedModel
        let current = status?.model ?? ""
        let changed = !current.isEmpty && !failure.rejectedModel.isEmpty && current != failure.rejectedModel
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                Text("@\(failure.handle) 上次请求未能使用 \(name)")
                    .fontWeight(.semibold).lineLimit(2)
                Spacer()
                Button { draft.dismissedRejection = failure.id } label: { Image(systemName: "xmark") }
                    .accessibilityLabel("关闭恢复提示")
            }
            Text(changed ? "当前已选 \(current)，请核对收件人后再发送。" :
                 status?.conciseIssue ?? "\(status?.summary ?? "Codex CLI")。本地列表不能确认账户权限。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                if failure.canRestore {
                    Button("取回原问题") {
                        guard draft.acceptsRecovery, let question = store.questionToRestore(failure) else { return }
                        draft.text = question
                    }
                    .disabled(!draft.acceptsRecovery)
                    .help(draft.text.isEmpty ? "只填入输入框，请核对收件人后再发送。" : "已有草稿，取回操作不会覆盖它。")
                }
                if !failure.alternatives.isEmpty {
                    Menu("切换成员模型") {
                        ForEach(failure.alternatives) { option in
                            Button(option.displayName) { store.chooseCodexAlternative(option.id, after: failure) }
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("切换会重置此成员在各任务的 CLI 会话，保留原聊天，不自动发送。")
                }
                Button(store.isCheckingCodex ? "正在检测…" : "重新检测") { store.recheckCodex() }
                    .disabled(store.isCheckingCodex)
                    .help("只检查本地版本和配置。")
            }
        }
        .font(.system(size: 12.5))
        .controlSize(.small)
        .buttonStyle(.link)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
    }
}
