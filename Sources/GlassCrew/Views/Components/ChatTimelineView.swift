import AppKit
import SwiftUI
import GlassCrewCore

extension ScrollGeometry {
    fileprivate var timelineGap: CGFloat {
        contentSize.height - (contentOffset.y + contentInsets.top) - containerSize.height
    }

    // A lazy stack can revise its estimate by thousands of points as a streamed
    // bubble wraps. AppKit then clamps an unchanged origin to the new end. This
    // is different from scrolling down, resizing, or rubber-banding at the edge.
    func readingOffset(after previous: ScrollGeometry) -> CGFloat? {
        let shrink = previous.contentSize.height - contentSize.height
        guard shrink > 40, previous.timelineGap > 0, timelineGap < 0,
              abs(previous.contentOffset.y - contentOffset.y) < 1,
              containerSize == previous.containerSize,
              contentInsets.top == previous.contentInsets.top,
              contentInsets.bottom == previous.contentInsets.bottom else { return nil }
        let target = previous.contentOffset.y - shrink
        return target >= -contentInsets.top && target.isFinite ? target : nil
    }
}

@MainActor
final class ChatScrollMemory {
    struct Location: Equatable {
        let id: UUID
        let alignment: CGFloat
    }
    let decisionDrafts = DecisionDrafts()
    var locations: [UUID: Location] = [:]
    var followsLatest: [UUID: Bool] = [:]

    func location(in roomID: UUID) -> Location? {
        followsLatest[roomID] == false ? locations[roomID] : nil
    }
}

struct ChatTimelineView: View {
    private static let measuredPageSize = 16
    private static let measuredByteLimit = 12 * 1024
    private static let bottomPadding: CGFloat = 16

    // A handful of long replies can allocate many screens of backing layers
    // if a VStack eagerly lays out every paragraph. Keep ordinary pages lazy
    // when they exceed the byte budget. For a missing tail, mount a bounded
    // suffix, always including at least the latest message.
    static func measuredLimit(_ messages: [ChatMessage], fallback: Bool) -> Int? {
        guard !messages.isEmpty, fallback || messages.count <= measuredPageSize else { return nil }
        var remaining = measuredByteLimit
        var count = 0
        for row in messages.suffix(measuredPageSize).reversed() {
            let bytes = row.content.utf8.count
            guard bytes <= remaining else { break }
            remaining -= bytes
            count += 1
        }
        if fallback { return max(1, count) }
        return count == messages.count ? count : nil
    }

    private struct RowSample: Equatable {
        let top: CGFloat
        let available: CGFloat
        let centred: Bool
    }

    // SwiftUI initially estimates positions for off-screen LazyVStack rows. Use the measured
    // row once it materializes. Only this small reference changes during the adjustment.
    @MainActor private final class Restoration {
        let location: ChatScrollMemory.Location
        var row: RowSample?
        var visible: ChatScrollMemory.Location?
        var appliedAnchor: CGFloat?
        init(_ location: ChatScrollMemory.Location) { self.location = location }
    }

    private struct MessageTailKey: Equatable {
        let roomId: UUID
        let count: Int
        let fixed: Int?
    }

    @ObservedObject var store: OrchestratorStore
    let roomId: UUID
    let scrollMemory: ChatScrollMemory
    @Binding var historyLimits: [UUID: Int]

    @State private var followsLatest: Bool
    // Keep the start of the loaded page fixed while reading. Replies may arrive
    // below it without evicting the first visible message from the collection.
    @State private var readingAtCount: Int?
    @State private var readingLimit: Int?
    @State private var useMeasuredPage = false
    @State private var isScrollingManually = false
    @State private var canvasWidth: CGFloat = 1200
    // The system writes scroll position continuously. Keep those writes outside
    // the state used to build the entire message stack.
    @MainActor @Observable fileprivate final class ScrollDriver {
        @ObservationIgnored weak var contentMarker: NSView?
        @ObservationIgnored weak var tailMarker: NSView?
        @ObservationIgnored var tailID: UUID?
        @ObservationIgnored var adjustment: Task<Void, Never>?
        @ObservationIgnored var reader: ChatScrollMemory.Location?

        func cancelAdjustment() {
            adjustment?.cancel()
            adjustment = nil
            reader = nil
        }

        func isTailVisible(_ id: UUID) -> Bool {
            guard id == tailID, let marker = tailMarker, marker.window != nil, !marker.isHiddenOrHasHiddenAncestor,
                  let scroll = marker.enclosingScrollView, scroll === contentMarker?.enclosingScrollView else { return false }
            let clip = scroll.contentView
            let frame = clip.convert(marker.bounds, from: marker)
            // A partially visible tail at the top of a blank viewport is also
            // a bad estimate. Compare against the document edge, not the window
            // height, because the composer can inset the visible area.
            let gap = clip.isFlipped ? clip.documentRect.maxY - frame.maxY : frame.minY - clip.documentRect.minY
            // NSClipView also covers the translucent header and the composer.
            // A marker behind either inset is not readable.
            let insets = scroll.contentInsets
            let top = clip.bounds.minY + (clip.isFlipped ? insets.top : insets.bottom)
            let bottom = clip.bounds.maxY - (clip.isFlipped ? insets.bottom : insets.top)
            return frame.minY >= top - 1 && frame.maxY <= bottom + 1
                && abs(gap - ChatTimelineView.bottomPadding) <= 3
        }

        var position: ScrollPosition
        init(_ value: ScrollPosition) { position = value }
    }
    // Keep a weak reference inside this timeline only. A programmatic ScrollPosition
    // jump would cancel the active wheel gesture, including its remaining deltas.
    private struct ContentMarker: NSViewRepresentable {
        let driver: ScrollDriver
        var tailID: UUID?
        // SwiftUI may update an off-window sizing copy after mounting the real
        // row. Only a marker attached to this window can describe the viewport.
        final class Pin: NSView {
            weak var driver: ScrollDriver?
            var tailID: UUID?

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                register()
            }

            func register() {
                guard let driver, window != nil else { return }
                if let tailID {
                    driver.tailMarker = self
                    driver.tailID = tailID
                } else {
                    driver.contentMarker = self
                }
            }
        }

        func makeNSView(context: Context) -> Pin { Pin(frame: .zero) }
        func updateNSView(_ view: Pin, context: Context) {
            view.driver = driver
            view.tailID = tailID
            view.register()
        }
    }

    @State private var driver: ScrollDriver
    @State private var restoring: Restoration?

    init(
        store: OrchestratorStore,
        roomId: UUID,
        scrollMemory: ChatScrollMemory,
        historyLimits: Binding<[UUID: Int]>
    ) {
        self.store = store
        self.roomId = roomId
        self.scrollMemory = scrollMemory
        self._historyLimits = historyLimits
        let saved = scrollMemory.location(in: roomId)
        self._followsLatest = State(initialValue: saved == nil)
        let history = saved == nil ? nil : store.rooms.first(where: { $0.id == roomId })?.messages
        self._readingAtCount = State(initialValue: history?.count)
        self._readingLimit = State(initialValue: history.flatMap { Self.measuredLimit($0, fallback: false) })
        self._restoring = State(initialValue: saved.map(Restoration.init))
        if let saved {
            self._driver = State(initialValue: ScrollDriver(ScrollPosition(id: saved.id, anchor: UnitPoint(x: 0.5, y: saved.alignment))))
        } else {
            self._driver = State(initialValue: ScrollDriver(ScrollPosition(idType: UUID.self, edge: .bottom)))
        }
    }

    var body: some View {
        @Bindable var driver = driver
        let room = store.rooms.first(where: { $0.id == roomId })
        let pending = room?.openDecisionIDs ?? []
        let fixed = readingAtCount == nil ? room.flatMap {
            Self.measuredLimit($0.messages, fallback: useMeasuredPage)
        } : readingLimit
        let limit = fixed ?? historyLimits[roomId, default: 160]
        let count = room?.messages.count ?? 0
        let arrivals = max(0, count - (readingAtCount ?? count))
        let measured = fixed != nil
        let messages: ArraySlice<ChatMessage> = room.map { $0.messages.suffix(limit + arrivals) } ?? []
        let agentsById = Dictionary(store.agents.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let activeOrchestratorId = store.activeOrchestrator?.id
        let tailKey = MessageTailKey(
            roomId: roomId,
            count: count, fixed: fixed
        )

        ScrollViewReader { proxy in
            ScrollView {
                timelineStack(
                    room: room, limit: limit, messages: messages, measured: measured, pending: pending,
                    agentsById: agentsById, activeOrchestratorId: activeOrchestratorId, proxy: proxy
                )
                .background {
                    ContentMarker(driver: driver).frame(width: 0, height: 0)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 22)
                .padding(.top, 16)
                .padding(.bottom, Self.bottomPadding)
            }
            .environment(\.followingReply, followsLatest && !isScrollingManually && restoring == nil)
            .disableNativeScrollEdgeEffect()
            .defaultScrollAnchor(.bottom)
            // A bottom size-change anchor lets SwiftUI realign a detached
            // viewport to incoming rows, even when the reader did not scroll.
            .defaultScrollAnchor(followsLatest ? .bottom : .top, for: .sizeChanges)
            .scrollPosition($driver.position)
            .onGeometryChange(for: CGFloat.self) { proxy in
                let bucketed = (proxy.size.width / 8).rounded() * 8
                return min(1200, max(480, bucketed))
            } action: { newWidth in
                if abs(newWidth - canvasWidth) >= 8 {
                    canvasWidth = newWidth
                }
            }
            .onScrollGeometryChange(for: ScrollGeometry.self) { $0 } action: { old, new in
                guard restoring == nil else { return }
                if old.containerSize != new.containerSize, old.containerSize != .zero,
                   new.containerSize != .zero, !isScrollingManually {
                    scheduleAdjustment()
                    return
                }
                if driver.adjustment != nil && !isScrollingManually { return }
                let wasNearBottom = old.timelineGap < 80
                let nearBottom = new.timelineGap < 80
                if (isScrollingManually || !followsLatest),
                   let y = new.readingOffset(after: old),
                   let scroll = driver.contentMarker?.enclosingScrollView {
                    let clip = scroll.contentView
                    clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
                    scroll.reflectScrolledClipView(clip)
                    if !wasNearBottom { setFollowing(false) }
                    return
                }
                guard wasNearBottom != nearBottom else { return }
                // Jumping to an old row can briefly place the estimated end
                // above the viewport. That is not a request to resume following.
                if !followsLatest, new.timelineGap < -80, !isScrollingManually,
                   !driver.position.isPositionedByUser { return }
                if nearBottom || isScrollingManually || driver.position.isPositionedByUser {
                    setFollowing(nearBottom)
                } else if followsLatest {
                    // A growing reply or a newly inserted progress bubble can temporarily
                    // move the edge out of view. Only user scrolling should opt out.
                    driver.position.scrollTo(edge: .bottom)
                }
            }
            .onScrollPhaseChange { _, phase in
                let manual = phase == .tracking || phase == .interacting || phase == .decelerating
                guard manual != isScrollingManually else { return }
                isScrollingManually = manual
                if manual {
                    driver.cancelAdjustment()
                    restoring = nil
                } else if followsLatest {
                    // Reattach the edge after rubber-banding. Otherwise SwiftUI
                    // can hold the last manual offset as more lines arrive.
                    scheduleAdjustment()
                }
            }
            .onDisappear { driver.cancelAdjustment() }
            .task(id: roomId) {
                guard let restore = restoring else {
                    scrollMemory.followsLatest[roomId] = followsLatest
                    return
                }
                let saved = restore.location
                if !messages.contains(where: { $0.id == saved.id }) {
                    guard let history = room?.messages, let index = history.lastIndex(where: { $0.id == saved.id }) else {
                        restoring = nil
                        scrollMemory.locations[roomId] = nil
                        setFollowing(true)
                        driver.position.scrollTo(edge: .bottom)
                        return
                    }
                    historyLimits[roomId] = history.count - index + 10
                }
                for _ in 0..<4 {
                    try? await Task.sleep(for: .milliseconds(18))
                    guard !Task.isCancelled, restoring === restore, store.selectedRoomId == roomId else { return }
                    guard let row = restore.row else {
                        restore.appliedAnchor = saved.alignment
                        driver.position.scrollTo(id: saved.id, anchor: UnitPoint(x: 0.5, y: saved.alignment))
                        continue
                    }
                    let error = row.top - row.available * saved.alignment
                    guard abs(error) > 0.5, abs(row.available) > 1 else { break }
                    // An early sample may still use the outgoing room's estimated offset.
                    // Refine from the clamped anchor SwiftUI actually received. Never carry
                    // an out-of-range correction into the next layout pass.
                    let next = (restore.appliedAnchor ?? saved.alignment) - error / row.available
                    let target = min(1, max(0, next))
                    restore.appliedAnchor = target
                    driver.position.scrollTo(id: saved.id, anchor: UnitPoint(x: 0.5, y: target))
                }
                guard !Task.isCancelled, restoring === restore, store.selectedRoomId == roomId else { return }
                // Switching away midway must not overwrite the last stable location
                // with a transient row from the lazy stack's first layout.
                if let visible = restore.visible { scrollMemory.locations[roomId] = visible }
                restoring = nil
            }
            .task(id: tailKey) {
                // A lazy stack can report a zero distance from the end before its
                // final row is on screen. Check the actual bubble after layout.
                guard !measured, followsLatest, restoring == nil, !isScrollingManually,
                      let lastID = messages.last?.id else { return }
                try? await Task.sleep(for: .milliseconds(36))
                guard !Task.isCancelled else { return }
                ensureTailVisible(lastID)
            }
            // Hold the note while the selected member is running. A failed or cancelled
            // dispatch reopens the original card, but never restores write permission.
            .onChange(of: store.isRoomBusy(roomId) ? nil : pending, initial: true) { _, ids in
                if let ids { scrollMemory.decisionDrafts.keep(ids, in: roomId) }
            }
            .onChange(of: tailKey) { old, new in
                guard old.roomId == new.roomId, new.count > old.count, followsLatest, !isScrollingManually else { return }
                // Use the edge instead of targeting a particular row. A reply can arrive
                // while SwiftUI is still laying out the user's preceding message.
                driver.position.scrollTo(edge: .bottom)
            }
            .overlay(alignment: .bottomTrailing) {
                if !followsLatest {
                    Button {
                        restoring = nil
                        setFollowing(true)
                        let destination = messages.last?.id
                        withAnimation(.easeOut(duration: 0.2)) {
                            driver.position.scrollTo(edge: .bottom)
                        } completion: {
                            if let destination { ensureTailVisible(destination) }
                        }
                    } label: {
                        Label(arrivals == 0 ? "回到最新" : "回到最新 · 新增 \(arrivals) 条", systemImage: "arrow.down")
                    }
                    .padding(.trailing, 18)
                    .padding(.bottom, 12)
                }
            }
        }
    }

    @ViewBuilder
    private func timelineStack(
        room: TaskRoom?, limit: Int, messages: ArraySlice<ChatMessage>, measured: Bool, pending: Set<UUID>,
        agentsById: [String: AgentConfig], activeOrchestratorId: String?, proxy: ScrollViewProxy
    ) -> some View {
        let size = min(limit, Self.measuredPageSize)
        if measured {
            // Keep these rows mounted for live-to-final handoff. While detached,
            // append further arrivals lazily without replacing the reader's row.
            VStack(spacing: 16) {
                timelineItems(room: room, limit: limit, messages: messages.prefix(size),
                              agentsById: agentsById, activeOrchestratorId: activeOrchestratorId,
                              proxy: proxy, pending: pending, showEarlier: messages.count < (room?.messages.count ?? 0))
                if messages.count > size {
                    LazyVStack(spacing: 16) {
                        timelineItems(room: room, limit: limit, messages: messages.dropFirst(size),
                                      agentsById: agentsById, activeOrchestratorId: activeOrchestratorId,
                                      proxy: proxy, pending: pending, showEarlier: false)
                    }
                }
            }
            .scrollTargetLayout()
        } else {
            LazyVStack(spacing: 16) {
                timelineItems(room: room, limit: limit, messages: messages,
                              agentsById: agentsById, activeOrchestratorId: activeOrchestratorId,
                              proxy: proxy, pending: pending, showEarlier: messages.count < (room?.messages.count ?? 0))
            }
            .scrollTargetLayout()
        }
    }

    @ViewBuilder
    private func timelineItems(
        room: TaskRoom?,
        limit: Int,
        messages: ArraySlice<ChatMessage>,
        agentsById: [String: AgentConfig],
        activeOrchestratorId: String?,
        proxy: ScrollViewProxy,
        pending: Set<UUID>,
        showEarlier: Bool
    ) -> some View {
        if let room {
            if showEarlier {
                Button("加载更早消息") {
                    let anchor = messages.first?.id
                    useMeasuredPage = false
                    readingLimit = nil
                    historyLimits[room.id] = max(historyLimits[room.id] ?? 0, limit + 160)
                    if let anchor {
                        DispatchQueue.main.async {
                            scrollNonAnimated(proxy: proxy, to: anchor, anchor: .top)
                        }
                    }
                }
                .buttonStyle(.borderless)
            }
            let targetID = restoring?.location.id
            let lastID = room.messages.last?.id
            ForEach(messages) { msg in
                let messageID = msg.id
                let agent = msg.agentId.flatMap { agentsById[$0] }
                let isOrchestrator = msg.agentId != nil && msg.agentId == activeOrchestratorId
                TimelineMessageRow(store: store, roomID: roomId, message: msg, agent: agent,
                                   isOrchestrator: isOrchestrator, canvasWidth: canvasWidth,
                                   draft: pending.contains(messageID)
                                       ? scrollMemory.decisionDrafts.draft(in: roomId, for: messageID) : nil)
                .background(alignment: .bottom) {
                    if messageID == lastID {
                        ContentMarker(driver: driver, tailID: messageID).frame(width: 1, height: 1)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .id(msg.id)
                // Lazy stacks estimate the height of unseen messages. Preserve the actual row
                // at the centre of the viewport and its alignment, not an estimated pixel offset.
                .onGeometryChange(for: RowSample?.self) { geometry in
                    guard let viewport = geometry.bounds(of: .scrollView), viewport.height > 0 else { return nil }
                    let height = geometry.size.height
                    let centred = viewport.midY >= -8 && viewport.midY < height + 8
                    guard centred || messageID == targetID else { return nil }
                    return RowSample(top: -viewport.minY, available: viewport.height - height, centred: centred)
                } action: { sample in
                    guard store.selectedRoomId == roomId else { return }
                    if messageID == targetID { restoring?.row = sample }
                    guard let sample, sample.centred else { return }
                    let fraction = abs(sample.available) > 1 ? sample.top / sample.available : 0.5
                    let location = ChatScrollMemory.Location(id: messageID, alignment: min(1, max(0, fraction)))
                    if let restoring { restoring.visible = location }
                    else if driver.reader == nil { scrollMemory.locations[roomId] = location }
                }
            }
        }
    }

    // A change in the viewport can leave ScrollPosition at its former origin
    // even while it claims to follow the bottom. Restore after layout settles.
    // Keep the first reading point across consecutive size changes and cancel
    // the delayed scroll as soon as a manual gesture starts or the room closes.
    private func scheduleAdjustment() {
        if driver.adjustment == nil { driver.reader = scrollMemory.location(in: roomId) }
        driver.adjustment?.cancel()
        driver.adjustment = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(45)) } catch { return }
            guard !Task.isCancelled else { return }
            let reader = driver.reader
            driver.adjustment = nil
            driver.reader = nil
            guard store.selectedRoomId == roomId, restoring == nil, !isScrollingManually else { return }
            if followsLatest {
                driver.position.scrollTo(edge: .bottom)
            } else if let saved = reader {
                driver.position.scrollTo(id: saved.id, anchor: UnitPoint(x: 0.5, y: saved.alignment))
            }
        }
    }

    private func ensureTailVisible(_ id: UUID) {
        guard !useMeasuredPage, followsLatest, !isScrollingManually, restoring == nil,
              store.selectedRoomId == roomId, !driver.isTailVisible(id),
              let messages = store.rooms.first(where: { $0.id == roomId })?.messages,
              Self.measuredLimit(messages, fallback: false) == nil, messages.last?.id == id else { return }
        // Only a missing tail needs a smaller, fully measured first page.
        // Earlier messages remain available through the usual history button.
        useMeasuredPage = true
        driver.position.scrollTo(edge: .bottom)
    }

    private func setFollowing(_ follow: Bool) {
        scrollMemory.followsLatest[roomId] = follow
        guard followsLatest != follow else { return }
        let history = follow ? nil : store.rooms.first(where: { $0.id == roomId })?.messages
        readingAtCount = history?.count
        readingLimit = history.flatMap { Self.measuredLimit($0, fallback: useMeasuredPage) }
        followsLatest = follow
    }

    private func scrollNonAnimated(proxy: ScrollViewProxy, to id: UUID, anchor: UnitPoint) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            proxy.scrollTo(id, anchor: anchor)
        }
    }
}
