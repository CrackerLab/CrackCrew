import SwiftUI
import GlassCrewCore

struct CompressionButton<Label: View>: View {
    @ObservedObject var store: OrchestratorStore
    var onCommit: () -> Void = {}
    @ViewBuilder var label: () -> Label
    @State private var preparing = false

    var body: some View {
        Button { preparing = true } label: {
            if preparing { ProgressView().controlSize(.small) }
            else { label() }
        }
        .disabled(preparing || !store.canModifyData || store.anyAgentBusyInCurrentRoom)
        .modifier(CompressionConfirmation(store: store, preparing: $preparing, onCommit: onCommit))
    }
}

struct CompressionConfirmation: ViewModifier {
    @ObservedObject var store: OrchestratorStore
    @Binding var preparing: Bool
    var onCommit: () -> Void = {}
    @State private var preview: CompressionPreview?
    @State private var presented = false

    func body(content: Content) -> some View {
        content
            .task(id: preparing) {
                guard preparing else { return }
                let next = await store.previewCompression()
                guard !Task.isCancelled else { return }
                preview = next
                presented = true
                preparing = false
            }
            .alert("压缩预览", isPresented: $presented) {
                Button("取消", role: .cancel) {}
                if let preview, preview.total > 0 {
                    Button(preview.remaining == 0 ? "保存摘要" : "确认压缩") {
                        store.compressCurrentRoomContext(confirmed: preview)
                        onCommit()
                    }
                }
            } message: {
                if let preview, preview.total > 0 {
                    Text("\(preview.agent) 将整理 \(preview.messages) 条对话，共 \(preview.total) 批，已完成 \(preview.reused) 批。预计还需 \(preview.remaining) 次模型调用。\n\n剩余对话片段约 \(preview.inputTokens) 个 Token，\(preview.referenceCost == "未知" ? "当前模型暂无单价，无法估算费用" : "输入参考费用约为 " + preview.referenceCost)。未计入提示词、滚动摘要和输出。\n\n每批完成后会保存进度。全部成功后将更新任务简报并重置本群会话。")
                } else if preview == nil {
                    Text("任务或成员已变化，请等待当前操作完成后重试。")
                } else {
                    Text("没有需要压缩的新增对话，不会调用模型。")
                }
            }
    }
}
