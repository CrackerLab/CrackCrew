import AppKit
import SwiftUI

/// Copy the original reply as one plain-text item. Rendered Markdown may
/// contain several independently selectable views, including code blocks.
struct CopyReplyButton: View {
    let text: String
    @State private var result: Bool?

    static func write(_ value: String, to pasteboard: NSPasteboard) -> Bool {
        guard !value.isEmpty else { return false }
        pasteboard.clearContents()
        return pasteboard.setString(value, forType: .string)
    }

    var body: some View {
        Button {
            result = Self.write(text, to: .general)
        } label: {
            Image(systemName: result == nil ? "doc.on.doc" : result == true ? "checkmark" : "exclamationmark.triangle")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(result == true ? GlassTheme.appleBlue : GlassTheme.textSecondary)
                .frame(width: 22, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(result == nil ? "复制完整回复" : result == true ? "已复制" : "复制失败")
        .help("复制完整回复，保留 Markdown 原文，不含进度和附件。")
        .task(id: result) {
            guard result != nil else { return }
            do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
            result = nil
        }
    }
}
