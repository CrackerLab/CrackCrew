import AppKit
import GlassCrewCore
import UniformTypeIdentifiers

/// Start the hold synchronously on drop. A mistimed Return must leave the
/// user's draft undisturbed even while Finder is resolving the first URL.
@MainActor final class AttachmentDrop {
    private weak var store: OrchestratorStore?
    private let batch: AttachmentBatch
    private var remaining: Set<Int>
    private var urls: [URL?]
    private var deadline: Task<Void, Never>?

    init?(count: Int, roomID: UUID, store: OrchestratorStore, timeout: Duration = .seconds(30)) {
        guard let batch = store.beginAttachmentBatch(in: roomID, count: count) else { return nil }
        self.store = store
        self.batch = batch
        remaining = Set(0..<count)
        urls = Array(repeating: nil, count: count)
        // A broken item provider must not keep a room blocked indefinitely.
        deadline = Task { [self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            finish()
        }
    }

    static func start(_ providers: [NSItemProvider], roomID: UUID, store: OrchestratorStore) -> Bool {
        guard let drop = AttachmentDrop(count: providers.count, roomID: roomID, store: store) else { return false }
        for (index, provider) in providers.enumerated() {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { [weak drop] item, _ in
                let url = (item as? URL) ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                Task { @MainActor [weak drop] in drop?.receive(url, at: index) }
            }
        }
        return true
    }

    func receive(_ url: URL?, at index: Int) {
        guard remaining.remove(index) != nil else { return }
        urls[index] = url?.isFileURL == true ? url : nil
        if remaining.isEmpty { finish() }
    }

    private func finish() {
        deadline?.cancel()
        deadline = nil
        remaining.removeAll()
        store?.resolveAttachments(urls.compactMap { $0 }, for: batch)
    }
}
