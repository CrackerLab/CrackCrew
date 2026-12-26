import AppKit
import GlassCrewCore
import SwiftUI

/// Consult the windows at the point of closing. No keystroke crosses the app
/// delegate, and draft text is never serialized or copied into a quit prompt.
@MainActor final class WindowDraftReview {
    static let shared = WindowDraftReview()
    private let windows = NSHashTable<WindowDraftAnchor.Anchor>.weakObjects()
    private var prompting = false
    var currentWork: () -> QuitWorkSummary? = { nil }
    var requestTermination: (() -> Void)?
    var confirmWork: (Int, QuitWorkSummary) -> Bool = { count, work in
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "还有工作未完成，确定要退出吗？"
        var lines: [String] = []
        if work.running > 0 { lines.append("正在执行的 \(work.running) 项工作会停止。已做出的修改不会自动撤销。") }
        if work.queued > 0 { lines.append("排队中的 \(work.queued) 个请求会取消，下次打开不会自动重发。") }
        if work.imports > 0 { lines.append("还有 \(work.imports) 批附件未完成导入。") }
        if work.undos > 0 { lines.append("文件回退尚未完成，建议稍后再退出。") }
        if count > 0 { lines.append("\(count) 个任务的未发送草稿也会丢弃。") }
        alert.informativeText = lines.joined(separator: "\n")
        alert.addButton(withTitle: "继续使用")
        let stop = alert.addButton(withTitle: count > 0 ? "停止并丢弃草稿退出" : "停止并退出")
        stop.hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }
    var confirm: (Int, Bool) -> Bool = { count, quitting in
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "还有 \(count) 个任务含未发送的内容"
        alert.informativeText = "输入框和选项卡里的草稿只保留在窗口中。" +
            (quitting ? "退出将丢弃这些草稿。" : "关闭这个窗口将丢弃其中的草稿。")
        alert.addButton(withTitle: "返回编辑")
        let discard = alert.addButton(withTitle: quitting ? "丢弃草稿并退出" : "丢弃草稿并关闭")
        discard.hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    func register(_ anchor: WindowDraftAnchor.Anchor) { windows.add(anchor) }
    func remove(_ anchor: WindowDraftAnchor.Anchor) { windows.remove(anchor) }

    func hasDraft(in id: UUID) -> Bool {
        windows.allObjects.contains { $0.window != nil && $0.unsent().contains(id) }
    }

    func allowQuit() -> Bool {
        var rooms = Set<UUID>()
        for anchor in windows.allObjects where anchor.window != nil {
            rooms.formUnion(anchor.unsent())
        }
        if let work = currentWork(), !work.isEmpty {
            guard !prompting else { return false }
            prompting = true
            defer { prompting = false }
            return confirmWork(rooms.count, work)
        }
        return allow(rooms, quitting: true)
    }

    func allowClose(_ window: NSWindow, drafts: Set<UUID>) -> Bool {
        guard !prompting else { return false }
        // Last window close also quits the application. Keep the window alive
        // through the single termination prompt and any save-error recovery.
        if let requestTermination, !drafts.isEmpty || currentWork()?.isEmpty == false,
           !windows.allObjects.contains(where: { $0.window != nil && $0.window !== window }) {
            requestTermination()
            return false
        }
        return allow(drafts, quitting: false)
    }

    func allow(_ rooms: Set<UUID>, quitting: Bool) -> Bool {
        guard !prompting else { return false }
        guard !rooms.isEmpty else { return true }
        prompting = true
        defer { prompting = false }
        return confirm(rooms.count, quitting)
    }
}

struct WindowDraftAnchor: NSViewRepresentable {
    let review: WindowDraftReview
    let unsent: @MainActor () -> Set<UUID>

    func makeNSView(context: Context) -> Anchor {
        let view = Anchor()
        view.review = review
        view.unsent = unsent
        return view
    }

    func updateNSView(_ view: Anchor, context: Context) { view.unsent = unsent }
    static func dismantleNSView(_ view: Anchor, coordinator: ()) { view.detach() }

    @MainActor final class Anchor: NSView, NSWindowDelegate {
        weak var review: WindowDraftReview?
        var unsent: @MainActor () -> Set<UUID> = { [] }
        // NSObject forwarding is nonisolated. Both queries below explicitly
        // stay on the main thread; background selectors use NSView alone.
        nonisolated(unsafe) private weak var previous: (any NSWindowDelegate)?
        private weak var attached: NSWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window !== attached else { return }
            detach()
            guard let window, let review, !window.isSheet else { return }
            // During a view replacement the retiring and incoming views may
            // briefly share a window. Keep a single bridge with one predecessor.
            (window.delegate as? Anchor)?.detach()
            attached = window
            review.register(self)
            previous = window.delegate
            window.delegate = self
        }

        func detach() {
            review?.remove(self)
            if let attached, attached.delegate === self { attached.delegate = previous }
            attached = nil
            previous = nil
        }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            guard previous?.windowShouldClose?(sender) ?? true else { return false }
            return review?.allowClose(sender, drafts: unsent()) ?? true
        }

        func windowWillClose(_ notification: Notification) {
            review?.remove(self)
            previous?.windowWillClose?(notification)
        }

        // Forward the original delegate's policies for resizing,
        // tabbing, restoration and full screen. Never install on sheets.
        nonisolated override func responds(to selector: Selector!) -> Bool {
            if super.responds(to: selector) { return true }
            guard Thread.isMainThread else { return false }
            return previous?.responds(to: selector) == true
        }

        nonisolated override func forwardingTarget(for selector: Selector!) -> Any? {
            if Thread.isMainThread, let target = previous,
               target.responds(to: selector) { return target }
            return super.forwardingTarget(for: selector)
        }
    }
}
