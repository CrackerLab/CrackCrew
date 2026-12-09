import CoreServices
import Foundation

final class WorkspaceChangeMonitor {
    private final class Handler {
        let report: @Sendable ([String], Bool) -> Void
        init(_ report: @escaping @Sendable ([String], Bool) -> Void) { self.report = report }
    }

    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "app.crackcrew.workspace.events", qos: .utility)
    private let handler: Handler

    init(root: URL, report: @escaping @Sendable ([String], Bool) -> Void) {
        handler = Handler(report)
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(handler).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let handler = Unmanaged<Handler>.fromOpaque(info).takeUnretainedValue()
            let events = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            let mustRescan = (0..<count).contains { index in
                flags[index] & UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged) != 0
            }
            handler.report(events, mustRescan)
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot)
        guard let stream = FSEventStreamCreate(nil, callback, &context, [root.path] as CFArray,
                                               FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3, flags) else { return }
        FSEventStreamSetDispatchQueue(stream, queue)
        if FSEventStreamStart(stream) {
            self.stream = stream
        } else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    deinit {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        queue.sync {}
        FSEventStreamRelease(stream)
    }
}
