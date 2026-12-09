import SwiftUI
import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    var finishSaving: (() async -> Void)?
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        configureMainWindow()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let finishSaving else { return .terminateNow }
        Task { @MainActor in
            await finishSaving()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func configureMainWindow() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            for window in NSApp.windows {
                window.titleVisibility = .hidden
                window.titlebarAppearsTransparent = true
                window.styleMask.insert(.fullSizeContentView)
                window.isMovableByWindowBackground = true
                window.minSize = NSSize(width: 820, height: 560)
            }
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
            MainWindowView(store: store)
                .frame(minWidth: 880, idealWidth: 1080, minHeight: 600, idealHeight: 740)
                .disabled(store.isLoadingData)
                .overlay {
                    if store.isLoadingData { ProgressView("正在打开任务记录") }
                }
                .onAppear {
                    appDelegate.finishSaving = { [weak store] in await store?.prepareToQuit() }
                }
                .onReceive(NotificationCenter.default.publisher(for: WorkspaceManager.storageFailure)) { notification in
                    if let detail = notification.object as? String { store.showToast(detail) }
                }
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("新建任务群") {
                    store.createNewRoom(title: "新任务", seedWelcome: false)
                }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(store.isLoadingData)
            }

            CommandMenu("协作") {
                Button("定时监工设置…") {
                    NotificationCenter.default.post(name: .glassCrewOpenWatchdogSheet, object: nil)
                }
                .keyboardShortcut("w", modifiers: [.command, .shift])

                Button("添加 AI 成员…") {
                    NotificationCenter.default.post(name: .glassCrewOpenAddAgentSheet, object: nil)
                }
                .keyboardShortcut("a", modifiers: [.command, .shift])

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

                Button("用量统计与缓存命中率") {
                    NotificationCenter.default.post(name: .glassCrewToggleUsageView, object: nil)
                }
                .keyboardShortcut("u", modifiers: .command)

                Button("记忆星图（银河 RAG）") {
                    NotificationCenter.default.post(name: .glassCrewToggleGalaxyView, object: nil)
                }
                .keyboardShortcut("g", modifiers: .command)

                Button("任务摘要面板") {
                    NotificationCenter.default.post(name: .glassCrewToggleOverviewInspector, object: nil)
                }
                .keyboardShortcut("i", modifiers: .command)

                Button("压缩当前对话上下文") {
                    store.compressCurrentRoomContext()
                }
                .keyboardShortcut("k", modifiers: [.command, .shift])

                Button("设置…") {
                    NotificationCenter.default.post(name: .glassCrewOpenSettingsSheet, object: nil)
                }
                .keyboardShortcut(",", modifiers: .command)

                if store.canUndoCurrentRoom {
                    Divider()
                    Button("撤回上一轮文件改动") {
                        store.undoLastRoundInCurrentRoom()
                    }
                    .keyboardShortcut("z", modifiers: [.command, .shift])
                }
            }
        }
    }
}
