import AppKit
import SwiftUI
import GlassCrewCore

struct MessageComposerView: View {
    @ObservedObject var store: OrchestratorStore
    @Binding var inputText: String
    @Binding var mentionSelectedIndex: Int
    @Binding var mentionDismissedAtText: String?
    @Binding var showPermissionPopover: Bool
    let activeOrchestratorName: String
    @Environment(\.colorScheme) private var scheme

    private var trimmedInput: String {
        inputText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var activeMentionQuery: String? {
        if mentionDismissedAtText == inputText { return nil }
        guard let atIdx = inputText.lastIndex(of: "@") else { return nil }
        let after = String(inputText[inputText.index(after: atIdx)...])
        if after.contains(" ") || after.contains("\n") { return nil }
        if atIdx > inputText.startIndex {
            let prev = inputText[inputText.index(before: atIdx)]
            // Only ignore ASCII alphanumeric prefixes (e.g. email@domain.com); allow CJK characters like "让@"
            if prev.isASCII && (prev.isLetter || prev.isNumber) { return nil }
        }
        return after.lowercased()
    }

    private var mentionCandidates: [AgentConfig] {
        guard let q = activeMentionQuery else { return [] }
        let roomCrew = store.currentRoomMembers
        if q.isEmpty { return roomCrew }
        return roomCrew.filter {
            $0.handle.lowercased().contains(q) || $0.name.lowercased().contains(q)
        }
    }

    var body: some View {
        let contextMetrics = store.currentRoomContextMetrics
        let showContextPill = contextMetrics.shouldSurfaceHint || store.isCompressingContext

        return VStack(alignment: .leading, spacing: 8) {
            // Implicit Context Compression Micro-Pill: 0px hidden on short chats; surfaces only when context grows heavy
            if showContextPill && mentionCandidates.isEmpty {
                HStack {
                    Spacer()
                    Button {
                        store.compressCurrentRoomContext()
                    } label: {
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
                                Text("一键压缩")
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
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(mentionCandidates.enumerated()), id: \.element.id) { idx, agent in
                        let isHighlighted = idx == min(mentionSelectedIndex, mentionCandidates.count - 1)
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
                                    .foregroundColor(GlassTheme.textTertiary)

                                Spacer(minLength: 10)

                                Text(agent.roleSummary)
                                    .font(.system(size: 11))
                                    .foregroundColor(GlassTheme.textTertiary)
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
                        .onHover { hovering in
                            if hovering { mentionSelectedIndex = idx }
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
                        .foregroundColor(GlassTheme.textSecondary)
                        .frame(width: 32, height: 32)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("添加参考文件到当前任务共享区")

                TextField(
                    "给总控 \(activeOrchestratorName) 发消息，或键入 @ 指定协作",
                    text: $inputText,
                    axis: .vertical
                )
                .textFieldStyle(.plain)
                .font(.system(size: 13.5))
                .foregroundColor(GlassTheme.textPrimary)
                .lineLimit(1...6)
                .padding(.vertical, 7)
                .onKeyPress(.upArrow) {
                    guard !mentionCandidates.isEmpty else { return .ignored }
                    mentionSelectedIndex = (mentionSelectedIndex - 1 + mentionCandidates.count) % mentionCandidates.count
                    return .handled
                }
                .onKeyPress(.downArrow) {
                    guard !mentionCandidates.isEmpty else { return .ignored }
                    mentionSelectedIndex = (mentionSelectedIndex + 1) % mentionCandidates.count
                    return .handled
                }
                .onKeyPress(.tab) {
                    guard !mentionCandidates.isEmpty else { return .ignored }
                    let safeIdx = min(max(0, mentionSelectedIndex), mentionCandidates.count - 1)
                    insertMention(mentionCandidates[safeIdx])
                    return .handled
                }
                .onKeyPress(.escape) {
                    guard !mentionCandidates.isEmpty else { return .ignored }
                    mentionDismissedAtText = inputText
                    return .handled
                }
                .onSubmit {
                    if !mentionCandidates.isEmpty {
                        let safeIdx = min(max(0, mentionSelectedIndex), mentionCandidates.count - 1)
                        insertMention(mentionCandidates[safeIdx])
                    } else {
                        submitInput()
                    }
                }

                if store.anyAgentBusyInCurrentRoom {
                    Button {
                        store.stopCurrentRoomRuns()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 9))
                            Text("停止")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .foregroundColor(GlassTheme.appleRed)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(
                            Capsule()
                                .fill(GlassTheme.appleRed.opacity(0.14))
                                .overlay {
                                    Capsule().strokeBorder(GlassTheme.appleRed.opacity(0.26), lineWidth: 0.5)
                                        .allowsHitTesting(false)
                                }
                        )
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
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
                    .foregroundColor(PermissionModePopover.tint(for: store.permissionMode))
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
                        .foregroundColor(trimmedInput.isEmpty ? GlassTheme.textTertiary : .white)
                        .frame(width: 30, height: 30)
                        .background(
                            Circle().fill(
                                trimmedInput.isEmpty
                                    ? GlassTheme.subtlePillFill(scheme)
                                    : GlassTheme.userBubbleBlue(scheme)
                            )
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(trimmedInput.isEmpty)
                .padding(.bottom, 1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .liquidGlassCard(cornerRadius: 24, interactive: false)
            .allowsWindowActivationEvents()
        }
        .frame(maxWidth: .infinity)
        .animation(.spring(response: 0.24, dampingFraction: 0.86), value: mentionCandidates.count)
        .onChange(of: inputText) { _, newValue in
            if mentionDismissedAtText != newValue {
                mentionDismissedAtText = nil
            }
            if mentionSelectedIndex >= mentionCandidates.count {
                mentionSelectedIndex = 0
            }
        }
    }

    private func submitInput() {
        let text = trimmedInput
        guard store.canModifyData, !text.isEmpty else { return }
        inputText = ""
        mentionDismissedAtText = nil
        mentionSelectedIndex = 0
        store.sendUserMessage(text)
    }

    private func insertMention(_ agent: AgentConfig) {
        if let atIdx = inputText.lastIndex(of: "@") {
            inputText = String(inputText[..<atIdx]) + "@\(agent.handle) "
        } else {
            inputText += "@\(agent.handle) "
        }
        mentionSelectedIndex = 0
        mentionDismissedAtText = nil
    }

    private func pickFilesToAttach() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.prompt = "共享给群内 AI"
        if panel.runModal() == .OK {
            store.attachFiles(panel.urls)
        }
    }
}
