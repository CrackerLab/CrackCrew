import SwiftUI
import AppKit
import GlassCrewCore

struct RoomSearchItem: Identifiable {
    enum Filter: String, CaseIterable {
        case all = "全部"
        case decisions = "等你决定"
        case drafts = "有草稿"
        case busy = "进行中"
    }

    let id: UUID
    let title: String
    let members: String
    let updated: Date
    let busy: Bool
    let hasDraft: Bool
    let questions: Int
    let waiting: Int
    private let searchKey: String

    @MainActor
    init(room: TaskRoom, store: OrchestratorStore, drafts: Set<UUID>) {
        id = room.id
        title = room.title
        updated = room.updatedAt
        let crew = store.members(in: room)
        members = crew.map { "@\($0.handle)" }.joined(separator: "   ")
        searchKey = Self.fold([room.title, members, crew.map(\.name).joined(separator: " ")].joined(separator: " "))
        busy = store.isRoomBusy(room.id)
        hasDraft = drafts.contains(room.id)
        questions = room.openDecisions.count
        waiting = store.workStatus(in: room.id).waiting.count
    }

    private static func fold(_ value: String) -> String {
        value.folding(options: [.widthInsensitive, .diacriticInsensitive, .caseInsensitive], locale: .current)
    }

    static func matches(_ items: [Self], query: String, filter: Filter) -> [Self] {
        let words = fold(query).split(whereSeparator: \.isWhitespace)
        return items.filter { item in
            switch filter {
            case .decisions: guard item.questions > 0 else { return false }
            case .drafts: guard item.hasDraft else { return false }
            case .busy: guard item.busy else { return false }
            case .all: break
            }
            return words.allSatisfy { item.searchKey.contains($0) }
        }
    }
}

/// Build the index when the sheet opens or the store changes. Typing in the
/// search field only filters compact titles and member names, never chat bodies.
struct RoomSwitcher: View {
    @ObservedObject var store: OrchestratorStore
    let drafts: ComposerDrafts
    let decisions: DecisionDrafts
    let select: (UUID) -> Void
    @State private var order: [UUID: Int] = [:]

    var body: some View {
        let unsent = drafts.unsentRooms.union(decisions.unsentRooms(in: store.rooms))
        let items = store.rooms.map { RoomSearchItem(room: $0, store: store, drafts: unsent) }
            .sorted {
                let left = order[$0.id] ?? .max
                let right = order[$1.id] ?? .max
                return left == right ? $0.updated > $1.updated : left < right
            }
        RoomSwitchResults(items: items, current: store.selectedRoomId, select: select)
            .onAppear {
                // Keep rows under the pointer while background replies update
                // timestamps. Live status and text can still change in place.
                order = Dictionary(uniqueKeysWithValues: items.enumerated().map { ($0.element.id, $0.offset) })
            }
    }
}

struct RoomSwitchResults: View {
    let items: [RoomSearchItem]
    let current: UUID?
    let select: (UUID) -> Void
    @State var query = ""
    @State var filter = RoomSearchItem.Filter.all
    @State private var highlighted: UUID?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let rows = RoomSearchItem.matches(items, query: query, filter: filter)
        let selected = highlighted.flatMap { id in rows.first { $0.id == id } }?.id ?? rows.first?.id
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("切换任务").font(.title2.bold())
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            RoomSearchField(text: Binding(get: { query }, set: {
                query = $0
                highlighted = nil
            }), handle: handle).frame(height: 30)
            Picker("筛选任务", selection: $filter) {
                ForEach(RoomSearchItem.Filter.allCases, id: \.self) { choice in
                    Text(choice.rawValue).tag(choice)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .onChange(of: filter) { _, _ in highlighted = nil }
            if rows.isEmpty {
                ContentUnavailableView("没有匹配的任务", systemImage: "magnifyingglass",
                                       description: Text("试试更短的关键词，或切换到「全部」。"))
                    .frame(maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 3) {
                            ForEach(rows) { item in
                                Button { choose(item.id) } label: {
                                    row(item, selected: selected == item.id)
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(selected == item.id ? .isSelected : [])
                                .id(item.id)
                            }
                        }
                        .padding(.trailing, 6)
                    }
                    .onChange(of: selected) { _, id in
                        if let id { proxy.scrollTo(id) }
                    }
                }
            }
            HStack {
                Text("\(rows.count) 个任务")
                Spacer()
                Text("↑ ↓ 选择      ↩ 打开      Esc 取消")
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(width: 560, height: 470)
    }

    private func row(_ item: RoomSearchItem, selected: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: current == item.id ? "checkmark.circle.fill" : "bubble.left.and.bubble.right")
                .foregroundStyle(current == item.id ? GlassTheme.appleBlue : GlassTheme.textSecondary)
                .frame(width: 22)
                .accessibilityLabel(current == item.id ? "当前任务" : "任务")
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: item.title).font(.system(size: 13.5, weight: .medium)).lineLimit(1)
                Text(verbatim: item.members.isEmpty ? "暂无可用成员" : item.members)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 4) {
                HStack(spacing: 7) {
                    if item.hasDraft { Text("草稿") }
                    if item.questions > 0 { Text("待决定 \(item.questions)").foregroundStyle(GlassTheme.actionText(scheme)) }
                    if item.busy { Text(item.waiting > 0 ? "排队 \(item.waiting)" : "进行中") }
                }
                Text(item.updated, format: .dateTime.month().day().hour().minute()).foregroundStyle(.secondary)
            }
            .font(.caption)
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(selected ? GlassTheme.appleBlue.opacity(scheme == .dark ? 0.25 : 0.11) : .clear,
                    in: RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
    }

    private func choose(_ id: UUID) {
        select(id)
        dismiss()
    }

    private func handle(_ command: RoomSearchField.Command, value: String) {
        // A Return arriving immediately after typing uses the field editor's
        // current value, even if SwiftUI has not drawn the new result list yet.
        if command == .cancel { dismiss(); return }
        let matches = RoomSearchItem.matches(items, query: value, filter: filter)
        guard !matches.isEmpty else { return }
        let index = matches.firstIndex { $0.id == highlighted } ?? 0
        switch command {
        case .up: highlighted = matches[max(0, index - 1)].id
        case .down: highlighted = matches[min(matches.count - 1, index + 1)].id
        case .open: choose(matches[index].id)
        case .cancel: break
        }
    }
}

struct RoomSearchField: NSViewRepresentable {
    enum Command { case up, down, open, cancel }
    @Binding var text: String
    let handle: (Command, String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.controlSize = .large
        field.placeholderString = "搜索任务名、成员或 @账号"
        field.setAccessibilityLabel("搜索任务和成员")
        field.stringValue = text
        field.delegate = context.coordinator
        DispatchQueue.main.async { [weak field] in
            guard let field, let window = field.window else { return }
            window.makeFirstResponder(field)
        }
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.owner = self
    }

    @MainActor final class Coordinator: NSObject, NSSearchFieldDelegate {
        var owner: RoomSearchField
        init(_ owner: RoomSearchField) { self.owner = owner }

        func controlTextDidChange(_ obj: Notification) {
            if let field = obj.object as? NSSearchField { owner.text = field.stringValue }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            let command: Command
            switch selector {
            case #selector(NSResponder.moveUp(_:)): command = .up
            case #selector(NSResponder.moveDown(_:)): command = .down
            case #selector(NSResponder.insertNewline(_:)): command = .open
            case #selector(NSResponder.cancelOperation(_:)): command = .cancel
            default: return false
            }
            owner.handle(command, textView.string)
            return true
        }
    }
}
