import SwiftUI
import GlassCrewCore

struct PermissionModePopover: View {
    let selectedMode: ExecutionPermissionMode
    let onSelect: (ExecutionPermissionMode) -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("执行权限与安全沙盒")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(GlassTheme.textPrimary)
                .padding(.horizontal, 8)
                .padding(.top, 4)

            ForEach(ExecutionPermissionMode.allCases) { mode in
                let isSelected = selectedMode == mode
                Button {
                    onSelect(mode)
                } label: {
                    HStack(alignment: .top, spacing: 9) {
                        Image(systemName: mode.iconName)
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundColor(Self.tint(for: mode))
                            .frame(width: 20)
                            .padding(.top, 1)

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(mode.shortTitle)
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundColor(GlassTheme.textPrimary)
                                Text(mode.badgeSubtitle)
                                    .font(.system(size: 10.5))
                                    .foregroundColor(GlassTheme.textTertiary)
                            }
                            Text(mode.description)
                                .font(.system(size: 11))
                                .foregroundColor(GlassTheme.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Spacer(minLength: 4)

                        if isSelected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundColor(GlassTheme.appleBlue)
                                .padding(.top, 2)
                        }
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(isSelected ? GlassTheme.sidebarRowSelectedFill(scheme) : Color.clear)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
            }

            Text("注：agy 与 codex 均已接入原生沙盒参数；opencode 运行在当前任务目录。")
                .font(.system(size: 10))
                .foregroundColor(GlassTheme.textTertiary)
                .padding(.horizontal, 8)
                .padding(.bottom, 4)
        }
        .padding(8)
        .frame(width: 316)
    }

    static func tint(for mode: ExecutionPermissionMode) -> Color {
        switch mode {
        case .safe: return GlassTheme.textSecondary
        case .auto: return GlassTheme.appleBlue
        case .turbo: return GlassTheme.appleOrange
        }
    }
}
