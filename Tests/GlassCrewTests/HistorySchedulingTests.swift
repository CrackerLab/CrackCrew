import Dispatch
import Foundation
import Synchronization
import Testing
@testable import GlassCrewCore

@Suite
struct HistorySchedulingTests {
    private struct Activity {
        var current: [Int: Int] = [:]
        var peak = 0
        var overlapped = false
        var completed = 0
    }

    private final class Probe: Sendable {
        let activity = Mutex(Activity())
    }

    @Test func aliasesSerializeAndIndependentRoomsOverlapWithTwoWorkers() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let scheduler = WorkspaceHistoryActor()
        let probe = Probe()
        let rendezvous = DispatchSemaphore(value: 0)
        let paths = try (0..<4).map { i -> [URL] in
            let dir = root.appendingPathComponent("d\(i)", isDirectory: true)
            let alias = root.appendingPathComponent("a\(i)", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try fm.createSymbolicLink(at: alias, withDestinationURL: dir)
            return [dir, alias]
        }
        await withTaskGroup(of: Bool.self) { group in
            for i in 0..<32 {
                let key = i % 4
                let dir = paths[key][(i / 4) % 2]
                group.addTask {
                    await scheduler.perform(at: dir) { _ in
                        let firstPair = probe.activity.withLock { a in
                            a.current[key, default: 0] += 1
                            if a.current[key] != 1 { a.overlapped = true }
                            let n = a.current.values.reduce(0, +)
                            a.peak = max(a.peak, n)
                            if a.completed == 0 && n == 2 {
                                rendezvous.signal()
                                rendezvous.signal()
                            }
                            return a.completed == 0
                        }
                        let ok = !firstPair || rendezvous.wait(timeout: .now() + .seconds(3)) == .success
                        Thread.sleep(forTimeInterval: 0.006)
                        probe.activity.withLock { a in
                            a.current[key, default: 0] -= 1
                            a.completed += 1
                        }
                        return ok
                    }
                }
            }
            for await ok in group { #expect(ok) }
        }
        let final = probe.activity.withLock { $0 }
        #expect(!final.overlapped)
        #expect(final.peak == 2)
        #expect(final.completed == 32)
    }

    @Test func indirectMetadataRunsAloneAndThrownJobsReturnTheirSlot() async throws {
        enum Fixture: Error { case failed }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let linked = root.appendingPathComponent("linked", isDirectory: true)
        let normal = root.appendingPathComponent("normal", isDirectory: true)
        for dir in [linked, normal] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        try Data("gitdir: ../normal/.git\n".utf8).write(to: linked.appendingPathComponent(".git"))
        let scheduler = WorkspaceHistoryActor()
        let probe = Probe()
        await withTaskGroup(of: Bool.self) { group in
            for i in 0..<16 {
                let dir = i.isMultiple(of: 2) ? linked : normal
                group.addTask {
                    do {
                        try await scheduler.perform(at: dir) { _ in
                            probe.activity.withLock { a in
                                a.current[0, default: 0] += 1
                                a.peak = max(a.peak, a.current[0]!)
                            }
                            Thread.sleep(forTimeInterval: 0.005)
                            probe.activity.withLock { a in
                                a.current[0, default: 0] -= 1
                                a.completed += 1
                            }
                            if i.isMultiple(of: 3) { throw Fixture.failed }
                        }
                        return !i.isMultiple(of: 3)
                    } catch Fixture.failed { return i.isMultiple(of: 3) }
                    catch { return false }
                }
            }
            for await ok in group { #expect(ok) }
        }
        let final = probe.activity.withLock { $0 }
        #expect(final.peak == 1)
        #expect(final.completed == 16)
    }

    @Test func separateManagersShareTheRepositoryDuringInitialization() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = WorkspaceManager(rootOverride: root)
        let second = WorkspaceManager(rootOverride: root)
        let room = TaskRoom(title: "Same", folderName: "shared")
        let dir = first.roomDirectory(for: room)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("preserve".utf8).write(to: dir.appendingPathComponent("note.txt"))
        await withTaskGroup(of: Bool.self) { group in
            for i in 0..<8 {
                let manager = i.isMultiple(of: 2) ? first : second
                group.addTask { await manager.createSilentSnapshotAsync(in: room, label: "snapshot \(i)") }
            }
            for await success in group { #expect(success) }
        }
        let text = try String(contentsOf: dir.appendingPathComponent("note.txt"), encoding: .utf8)
        #expect(text == "preserve")
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent(".git/HEAD").path))
    }
}
