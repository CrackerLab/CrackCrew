import Darwin
import Foundation

public struct GlobalMemorySnapshot: Sendable {
    public let text: String
    let contents: Data?
}

public enum GlobalMemoryEditError: LocalizedError, Equatable {
    case changed
    case invalidFile
    case invalidText
    case readOnly

    public var errorDescription: String? {
        switch self {
        case .changed: return "MEMORY.md 已在别处更新。请先保留草稿，再重新读取。"
        case .invalidFile: return "MEMORY.md 不是可编辑的普通文件。"
        case .invalidText: return "MEMORY.md 不是有效的 UTF-8 文本。"
        case .readOnly: return "本地数据当前无法写入。"
        }
    }
}

enum GlobalMemoryFile {
    static func read(at url: URL) throws -> GlobalMemorySnapshot {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else {
            let error = errno
            if error == ENOENT { return GlobalMemorySnapshot(text: "", contents: nil) }
            if error == ELOOP { throw GlobalMemoryEditError.invalidFile }
            throw posixError(error)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw posixError(errno) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw GlobalMemoryEditError.invalidFile }
        let contents = try handle.readToEnd() ?? Data()
        guard let text = String(data: contents, encoding: .utf8) else {
            throw GlobalMemoryEditError.invalidText
        }
        return GlobalMemorySnapshot(text: text, contents: contents)
    }

    static func write(_ text: String, replacing original: GlobalMemorySnapshot, at url: URL) throws -> GlobalMemorySnapshot {
        let contents = Data(text.utf8)
        let current = try read(at: url)
        guard current.contents == original.contents else { throw GlobalMemoryEditError.changed }
        if current.contents == nil {
            try create(contents, at: url)
        } else if current.contents != contents {
            try contents.write(to: url, options: .atomic)
        }
        return GlobalMemorySnapshot(text: text, contents: contents)
    }

    static func create(_ contents: Data, at url: URL) throws {
        let stagingURL = url.deletingLastPathComponent().appendingPathComponent(".memory-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: stagingURL) }
        try contents.write(to: stagingURL, options: .withoutOverwriting)
        guard link(stagingURL.path, url.path) == 0 else {
            let error = errno
            if error == EEXIST { throw GlobalMemoryEditError.changed }
            throw posixError(error)
        }
    }

    private static func posixError(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}
