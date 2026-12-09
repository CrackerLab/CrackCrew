import Darwin
import Foundation

struct WorkspaceFileInventory {
    let paths: [String]
    private let directories: [String: DirectoryStamp]
    private let isComplete: Bool
    var entryCount: Int { paths.count + directories.count }

    private struct DirectoryStamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init?(path: String) {
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
            device = info.st_dev
            inode = info.st_ino
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    init(root: URL) {
        var complete = true
        var directories: [String: DirectoryStamp] = [:]
        var paths: [String] = []
        if let stamp = DirectoryStamp(path: root.path) {
            directories[root.path] = stamp
        } else {
            complete = false
        }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey]
        let invisible = Set(["AGENTS.md", "GEMINI.md", "CLAUDE.md"])
        if let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys),
                                                       options: [.skipsHiddenFiles], errorHandler: { _, _ in
            complete = false
            return true
        }) {
            for case let file as URL in files {
                guard let values = try? file.resourceValues(forKeys: keys) else {
                    complete = false
                    continue
                }
                if values.isDirectory == true {
                    if let stamp = DirectoryStamp(path: file.path) {
                        directories[file.path] = stamp
                    } else {
                        complete = false
                    }
                } else if values.isRegularFile == true,
                          let path = WorkspaceManager.relativePath(of: file, inside: root),
                          !invisible.contains(path), !path.hasPrefix(".") {
                    paths.append(path)
                }
            }
        } else {
            complete = false
        }
        self.paths = paths.sorted()
        self.directories = directories
        isComplete = complete
    }

    // Directory metadata changes when any child's name, existence or file type changes.
    // Validate synchronously so a handoff also sees edits made before FSEvents is delivered.
    func isCurrent() -> Bool {
        isComplete && directories.allSatisfy { DirectoryStamp(path: $0.key) == $0.value }
    }
}
