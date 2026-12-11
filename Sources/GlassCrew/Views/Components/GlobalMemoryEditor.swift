import GlassCrewCore
import Observation
import SwiftUI

@MainActor
@Observable
final class GlobalMemoryEditor {
    enum Issue {
        case load(String)
        case changed(String)
        case save(String)

        var message: String {
            switch self {
            case .load(let message), .changed(let message), .save(let message): return message
            }
        }

        var retryReading: Bool {
            switch self {
            case .load, .changed: return true
            case .save: return false
            }
        }
    }

    var text = ""
    private(set) var issue: Issue?
    private var original: GlobalMemorySnapshot?
    private var readingID: UUID?
    private var isSaving = false

    var isLoading: Bool { readingID != nil || original == nil && issue == nil }
    var canEdit: Bool { !isLoading && !isSaving && original != nil }
    var canSave: Bool { canEdit && issue?.retryReading != true }

    func load(using store: OrchestratorStore, force: Bool = false) async {
        guard !isSaving, original == nil || force else { return }
        let id = UUID()
        readingID = id
        defer { if readingID == id { readingID = nil } }
        do {
            let snapshot = try await store.loadGlobalMemoryForEditing()
            guard readingID == id, !Task.isCancelled else { return }
            original = snapshot
            text = snapshot.text
            issue = nil
        } catch {
            guard readingID == id, !Task.isCancelled else { return }
            // Keep an existing draft visible if an explicit reload also fails.
            issue = .load("无法读取 MEMORY.md：\\(error.localizedDescription)")
        }
    }

    func save(using store: OrchestratorStore) async -> Bool {
        guard canSave, let original else { return false }
        isSaving = true
        defer { isSaving = false }
        do {
            self.original = try await store.saveGlobalMemoryAndSync(text, replacing: original)
            issue = nil
            return true
        } catch GlobalMemoryEditError.changed {
            issue = .changed(GlobalMemoryEditError.changed.localizedDescription)
        } catch {
            issue = .save("无法保存 MEMORY.md：\\(error.localizedDescription)")
        }
        return false
    }
}

struct GlobalMemoryEditorStatus: View {
    let editor: GlobalMemoryEditor
    let onReload: () -> Void

    var body: some View {
        if editor.isLoading {
            ProgressView("正在读取 MEMORY.md…")
                .controlSize(.small)
        } else if let issue = editor.issue {
            VStack(alignment: .leading, spacing: 4) {
                Text(issue.message)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                if issue.retryReading {
                    Button("重新读取", action: onReload)
                        .controlSize(.small)
                }
            }
        }
    }
}
