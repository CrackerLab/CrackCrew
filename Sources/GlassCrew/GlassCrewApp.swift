import SwiftUI
import GlassCrewCore
import AppKit

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    var finishSaving: (() async -> [String])?
    var cancelQuit: (() -> Void)?
    let draftReview = WindowDraftReview.shared
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        configureMainWindow()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard draftReview.allowQuit() else { return .terminateCancel }
        guard let finishSaving else { return .terminateNow }
        Task { @MainActor in
            let errors = await finishSaving()
            if errors.isEmpty {
                sender.reply(toApplicationShouldTerminate: true)
                return
            }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "部分数据尚未保存"
            alert.informativeText = errors.joined(separator: "\n")
            alert.addButton(withTitle: "返回重试")
            alert.addButton(withTitle: "仍然退出")
            let shouldQuit = alert.runModal() == .alertSecondButtonReturn
            if !shouldQuit { cancelQuit?() }
            sender.reply(toApplicationShouldTerminate: shouldQuit)
        }
        return .terminateLater
    }

    private func configureMainWindow() {
        DispatchQueue.main.async {
            let window = NSApp.keyWindow ?? NSApp.windows.first(where: \.isVisible)
            window?.titleVisibility = .hidden
            window?.titlebarAppearsTransparent = true
            window?.contentMinSize = MainWindowView.minimumContentSize
            window?.isMovableByWindowBackground = false
            NSApp.activate()
            window?.makeKeyAndOrderFront(nil)
        }
    }
}

@main
struct GlassCrewApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var store = OrchestratorStore()
    @AppStorage("glasscrew.appearance") private var appearanceRaw: String = AppAppearanceMode.system.rawValue

    var body: some Scene {
        WindowGroup("CrackCrew") {
            MainWindowView(store: store, draftReview: appDelegate.draftReview)
                .frame(minWidth: MainWindowView.minimumContentSize.width, idealWidth: 1080,
                       minHeight: MainWindowView.minimumContentSize.height, idealHeight: 740)
                .disabled(store.isLoadingData)
                .overlay {
                    if store.isLoadingData { ProgressView("正在打开任务记录") }
                }
                .safeAreaInset(edge: .top, spacing: 0) {
                    if let issue = store.storageReadOnlyError ?? store.storageWriteError ?? store.usageWriteError {
                        HStack {
                            Label(issue, systemImage: "exclamationmark.triangle")
                                .font(.callout)
                                .textSelection(.enabled)
                            Spacer()
                            if store.storageReadOnlyError != nil {
                                Button("打开数据目录") { store.openWorkspaceRootFolder() }
                            } else {
                                Button("重试保存") { Task { await store.finishSaving() } }
                            }
                        }
                        .padding(10)
                        .background(.regularMaterial)
                    }
                }
                .onAppear {
                    appDelegate.draftReview.currentWork = { [weak store] in store?.workAtQuit }
                    appDelegate.draftReview.requestTermination = {
                        DispatchQueue.main.async { NSApp.terminate(nil) }
                    }
                    appDelegate.finishSaving = { [weak store] in await store?.prepareToQuit() ?? [] }
                    appDelegate.cancelQuit = { [weak store] in store?.cancelQuit() }
                }
                .onReceive(NotificationCenter.default.publisher(for: WorkspaceManager.storageFailure)) { notification in
                    if let notice = notification.object as? WorkspaceManager.StorageNotice {
                        store.updateStorageStatus(notice)
                    }
                }
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {
                WorkspaceCommandButton("新建任务群", .create)
                .keyboardShortcut("n", modifiers: .command)
                .disabled(store.isLoadingData || !store.canModifyData)
            }

            CommandMenu("协作") {
                WorkspaceCommandButton("切换任务…", .switchRoom)
                    .keyboardShortcut("k", modifiers: .command)
                    .disabled(store.isLoadingData)
                WorkspaceCommandButton("重命名当前任务…", .rename)
                    .disabled(store.currentRoom == nil || !store.canModifyData)
                Divider()

                WorkspaceCommandButton("定时监工设置…", .watchdog)
                .keyboardShortcut("w", modifiers: [.command, .shift])
                .disabled(!store.canModifyData)

                WorkspaceCommandButton("添加 AI 成员…", .add)
                .keyboardShortcut("a", modifiers: [.command, .shift])
                .disabled(!store.canModifyData)

                Divider()

                Menu("外观") {
                    ForEach(AppAppearanceMode.allCases) { mode in
                        Button(mode.displayName) {
                            appearanceRaw = mode.rawValue
                            mode.applyToApplication()
                        }
                    }
                }

                Divider()

                WorkspaceCommandButton("用量统计与缓存命中率", .usage)
                .keyboardShortcut("u", modifiers: .command)

                WorkspaceCommandButton("记忆星图（银河 RAG）", .galaxy)
                .keyboardShortcut("g", modifiers: .command)

                WorkspaceCommandButton("任务摘要面板", .inspector)
                .keyboardShortcut("i", modifiers: .command)

                RoomMenuButtons()

                WorkspaceCommandButton("设置…", .settings)
                .keyboardShortcut(",", modifiers: .command)

                if store.canUndoCurrentRoom {
                    Divider()
                    WorkspaceCommandButton("预览上一轮文件回退…", .undo)
                    .keyboardShortcut("z", modifiers: [.command, .option])
                }
            }
        }
    }
}

enum WorkspaceCommand {
    case create, switchRoom, rename, watchdog, add, usage, galaxy, inspector, settings, undo
}

struct WorkspaceMenuActions {
    let perform: @MainActor (WorkspaceCommand) -> Void
}

private struct WorkspaceCommandButton: View {
    @FocusedValue(\.workspaceMenu) private var window
    let title: String
    let command: WorkspaceCommand

    init(_ title: String, _ command: WorkspaceCommand) {
        self.title = title
        self.command = command
    }

    var body: some View {
        Button(title) { window?.perform(command) }
            .disabled(window == nil)
    }
}

struct RoomMenuActions {
    let find: (@MainActor () -> Void)?
    let preview: (@MainActor () -> Void)?
}

extension FocusedValues {
    private struct WorkspaceKey: FocusedValueKey { typealias Value = WorkspaceMenuActions }
    var workspaceMenu: WorkspaceMenuActions? {
        get { self[WorkspaceKey.self] }
        set { self[WorkspaceKey.self] = newValue }
    }

    private struct RoomKey: FocusedValueKey { typealias Value = RoomMenuActions }

    var roomMenu: RoomMenuActions? {
        get { self[RoomKey.self] }
        set { self[RoomKey.self] = newValue }
    }
}

private struct RoomMenuButtons: View {
    @FocusedValue(\.roomMenu) private var actions

    var body: some View {
        Button("在当前群中查找…") { actions?.find?() }
            .keyboardShortcut("f", modifiers: .command)
            .disabled(actions?.find == nil)
        Button("预览压缩当前对话…") { actions?.preview?() }
            .keyboardShortcut("k", modifiers: [.command, .shift])
            .disabled(actions?.preview == nil)
    }
}
