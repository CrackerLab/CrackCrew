import SwiftUI
import GlassCrewCore

struct ChatTimelineView: View {
    @ObservedObject var store: OrchestratorStore
    @Binding var followsLatest: Bool
    @Binding var savedChatAnchors: [UUID: UUID]
    @Binding var visibleChatAnchor: UUID?
    @Binding var historyLimits: [UUID: Int]
    let detailWidth: CGFloat

    var body: some View {
        ScrollViewReader { proxy in
            let scroll = ScrollView {
                LazyVStack(spacing: 16) {
                    if let room = store.currentRoom {
                        let limit = historyLimits[room.id, default: 160]
                        let messages = room.messages.suffix(limit)
                        if messages.count < room.messages.count {
                            Button("加载更早消息") {
                                let anchor = messages.first?.id
                                historyLimits[room.id] = limit + 160
                                if let anchor { DispatchQueue.main.async { proxy.scrollTo(anchor, anchor: .top) } }
                            }
                            .buttonStyle(.borderless)
                        }
                        ForEach(messages) { msg in
                            let agent = store.agents.first { $0.id == msg.agentId }
                            let isOrchestrator = msg.agentId == store.activeOrchestrator?.id
                            Group {
                                if msg.isStreaming, let live = store.liveMessage(for: msg.id) {
                                    LiveMessageBubble(live: live, agent: agent, isOrchestrator: isOrchestrator,
                                                      canvasWidth: detailWidth,
                                                      onOpenFile: store.openFileCard) {
                                        if followsLatest { scrollToBottom(proxy: proxy, animated: false) }
                                    }
                                } else {
                                    MessageBubbleView(message: msg, agent: agent, isOrchestrator: isOrchestrator,
                                                      canvasWidth: detailWidth,
                                                      onOpenFile: store.openFileCard)
                                }
                            }
                            .id(msg.id)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 22)
                .padding(.top, 16)
                .padding(.bottom, 16)
                .scrollTargetLayout()
            }
            .defaultScrollAnchor(.bottom)
            .scrollPosition(id: $visibleChatAnchor, anchor: .top)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentSize.height - geometry.visibleRect.maxY < 100
            } action: { _, nearBottom in
                followsLatest = nearBottom
            }
            .onAppear {
                DispatchQueue.main.async {
                    scrollToBottom(proxy: proxy, animated: false)
                }
            }
            .onChange(of: store.selectedRoomId) { old, new in
                if let old { savedChatAnchors[old] = followsLatest ? nil : visibleChatAnchor }
                let anchor = new.flatMap { savedChatAnchors[$0] }
                followsLatest = anchor == nil
                DispatchQueue.main.async {
                    if let anchor { proxy.scrollTo(anchor, anchor: .top) }
                    else { scrollToBottom(proxy: proxy, animated: false) }
                }
            }
            .onChange(of: store.currentRoom?.messages.count) { _, _ in
                if followsLatest { scrollToBottom(proxy: proxy) }
            }

            scroll
                .mask(timelineEdgeFadeMask)
                .overlay(alignment: .bottomTrailing) {
                    if !followsLatest {
                        Button {
                            followsLatest = true
                            scrollToBottom(proxy: proxy)
                        } label: {
                            Label("回到最新", systemImage: "arrow.down")
                        }
                        .padding(.trailing, 18)
                        .padding(.bottom, 12)
                    }
                }
        }
    }

    private var timelineEdgeFadeMask: some View {
        GeometryReader { geo in
            let h = max(1, geo.size.height)
            let topClearEnd = min(0.25, 44.0 / h)
            let topOpaqueStart = min(0.35, 66.0 / h)
            let bottomOpaqueEnd = max(0.65, (h - 76.0) / h)
            let bottomClearStart = max(0.75, (h - 54.0) / h)

            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0.0),
                    .init(color: .clear, location: topClearEnd),
                    .init(color: .black, location: topOpaqueStart),
                    .init(color: .black, location: bottomOpaqueEnd),
                    .init(color: .clear, location: bottomClearStart),
                    .init(color: .clear, location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .ignoresSafeArea()
    }

    private func scrollToBottom(proxy: ScrollViewProxy, animated: Bool = true) {
        guard let lastId = store.currentRoom?.messages.last?.id else { return }
        if animated {
            withAnimation(.easeOut(duration: 0.2)) {
                proxy.scrollTo(lastId, anchor: .bottom)
            }
        } else {
            proxy.scrollTo(lastId, anchor: .bottom)
        }
    }
}
