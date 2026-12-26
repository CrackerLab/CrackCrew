import SwiftUI
import GlassCrewCore

struct RoomRenameRequest: Identifiable {
    let id: UUID
    let title: String
    init(_ room: TaskRoom) {
        id = room.id
        title = room.title
    }
}

struct RoomRenameSheet: View {
    @ObservedObject var store: OrchestratorStore
    let request: RoomRenameRequest
    @State private var text: String
    @FocusState private var editing: Bool
    @Environment(\.dismiss) private var dismiss

    init(store: OrchestratorStore, request: RoomRenameRequest) {
        self.store = store
        self.request = request
        _text = State(initialValue: request.title)
    }

    var body: some View {
        let title = TaskRoom.validatedTitle(text)
        let unchanged = store.rooms.first { $0.id == request.id }?.title.utf8.elementsEqual(request.title.utf8) == true
        VStack(alignment: .leading, spacing: 14) {
            Text("重命名任务").font(.title2.bold())
            TextField("任务名称", text: $text).focused($editing)
                .textFieldStyle(.roundedBorder).controlSize(.large)
            if !unchanged {
                Text("该任务已被重命名或删除，请关闭后重新打开。").foregroundStyle(.secondary)
            } else if title == nil {
                Text("请输入单行名称，最多 80 个字。").foregroundStyle(.secondary)
            } else {
                Text("只修改显示名称，任务文件夹、聊天和成员会保留。").foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    if store.renameRoom(request.id, from: request.title, to: text) { dismiss() }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!unchanged || title == nil || !store.canModifyData)
            }
        }
        .padding(22)
        .frame(width: 432)
        .onAppear { editing = true }
    }
}
