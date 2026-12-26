import SwiftUI
import GlassCrewCore

struct RoomHistorySheet: View {
    let room: TaskRoom
    @Environment(\.dismiss) private var dismiss
    @FocusState private var editing: Bool
    @State private var index: RoomHistorySearch?
    @State private var query = ""
    @State private var author: String?
    @State private var useDay = false
    @State private var day = Date()
    @State private var hits: [Int] = []
    @State private var position = 0
    @State private var completed: Filter?

    private struct Filter: Equatable, Sendable {
        let text: String
        let author: String?
        let day: Date?
    }

    private var filter: Filter {
        Filter(text: query.trimmingCharacters(in: .whitespacesAndNewlines), author: author, day: useDay ? day : nil)
    }

    private var ready: Bool { completed == filter }
    private var selected: Int? { ready && hits.indices.contains(position) ? hits[position] : nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("群内查找", systemImage: "magnifyingglass").font(.headline)
                Text(room.title).lineLimit(1).foregroundStyle(.secondary)
                Spacer()
                Text("打开时共 \(room.messages.count) 条").foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                TextField("查找消息正文", text: $query)
                    .focused($editing)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { move(1) }
                Picker("发言人", selection: $author) {
                    Text("全部发言人").tag(String?.none)
                    ForEach(index?.authors ?? []) { item in
                        Text(item.name).tag(Optional(item.id))
                    }
                }
                .labelsHidden()
                .frame(width: 132)
                Toggle("指定日期", isOn: $useDay)
                DatePicker("日期", selection: $day, displayedComponents: .date)
                    .labelsHidden()
                    .disabled(!useDay)
                    .fixedSize()
            }
            HStack {
                if !ready {
                    Text("正在查找…").foregroundStyle(.secondary)
                } else {
                    Text(hits.isEmpty ? "没有匹配项" : "第 \(position + 1) 项，共 \(hits.count) 项")
                        .monospacedDigit()
                    if let selected {
                        Text("·  原对话第 \(selected + 1) 条").foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("较新一项") { move(-1) }
                    .keyboardShortcut(.upArrow, modifiers: .command)
                    .disabled(!ready || hits.count < 2)
                Button("较早一项") { move(1) }
                    .keyboardShortcut(.downArrow, modifiers: .command)
                    .disabled(!ready || hits.count < 2)
            }
            Group {
                if let index, let selected {
                    transcript(index, selected: selected)
                } else if !ready {
                    ProgressView().controlSize(.small)
                } else {
                    ContentUnavailableView("没有匹配的消息", systemImage: "magnifyingglass",
                                           description: Text("试试其他关键词，或清除发言人和日期筛选。"))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
            HStack {
                Button("清除筛选") {
                    query = ""
                    author = nil
                    useDay = false
                    editing = true
                }
                Text("按回车查找较早一项，按 Esc 返回原位置。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("返回原位置") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 720, height: 480)
        .task {
            editing = true
            let rows = room.messages
            let built = await Task.detached(priority: .userInitiated) {
                RoomHistorySearch(messages: rows)
            }.value
            guard !Task.isCancelled else { return }
            index = built
        }
        .task(id: index == nil ? nil : filter) {
            guard let index else { return }
            let request = filter
            if !request.text.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
            guard !Task.isCancelled else { return }
            let work = Task.detached(priority: .userInitiated) {
                try index.matches(request.text, author: request.author, day: request.day)
            }
            let found = await withTaskCancellationHandler {
                try? await work.value
            } onCancel: {
                work.cancel()
            }
            guard !Task.isCancelled, let found, request == filter else { return }
            position = 0
            hits = found
            completed = request
        }
    }

    private func move(_ step: Int) {
        guard ready, !hits.isEmpty else { return }
        position = (position + step + hits.count) % hits.count
    }

    private func transcript(_ index: RoomHistorySearch, selected: Int) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 6) {
                    ForEach(index.context(around: selected), id: \.self) { offset in
                        let message = index.messages[offset]
                        let active = offset == selected
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(message.senderName).fontWeight(.medium)
                                Text(message.timestamp.formatted(date: .numeric, time: .shortened))
                                if active { Text("当前结果").foregroundStyle(Color.accentColor) }
                                if message.isError { Text("未完成").foregroundStyle(.orange) }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            bodyText(message.content, highlight: active ? filter.text : "")
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(active ? Color.accentColor.opacity(0.11) : .clear,
                                    in: RoundedRectangle(cornerRadius: 8))
                        .id(offset)
                    }
                }
                .padding(8)
            }
            .onChange(of: selected, initial: true) { _, value in
                proxy.scrollTo(value, anchor: .top)
            }
        }
    }

    private func bodyText(_ text: String, highlight: String) -> Text {
        guard !highlight.isEmpty, let range = text.localizedStandardRange(of: highlight) else {
            return Text(verbatim: text.isEmpty ? "（无正文）" : text)
        }
        var match = AttributedString(text[range])
        match.backgroundColor = Color.yellow.opacity(0.45)
        return Text(AttributedString(text[..<range.lowerBound]) + match + AttributedString(text[range.upperBound...]))
    }
}
