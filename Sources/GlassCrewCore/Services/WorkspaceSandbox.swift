import Foundation
import Darwin

enum WorkspaceSandbox {
    static let executable = URL(fileURLWithPath: "/usr/bin/sandbox-exec")

    static func profile(
        mode: ExecutionPermissionMode, directory: URL,
        driver: DriverType, environment: [String: String]
    ) -> String? {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { return nil }
        let room = canonicalPath(directory)
        let temporary = canonicalPath(FileManager.default.temporaryDirectory)
        var writablePaths = [temporary]
        if driver == .opencodeCLI {
            let home = FileManager.default.homeDirectoryForCurrentUser
            for (variable, fallback) in [("XDG_DATA_HOME", ".local/share"), ("XDG_STATE_HOME", ".local/state"), ("XDG_CACHE_HOME", ".cache")] {
                let configured = environment[variable].flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil }
                let path = canonicalPath((configured ?? home.appendingPathComponent(fallback)).appendingPathComponent("opencode"))
                if path != room && !room.hasPrefix(path + "/") && !path.hasPrefix(room + "/") {
                    writablePaths.append(path)
                }
            }
        }
        if mode == .auto { writablePaths.append(room) }
        let clauses = writablePaths.map { "(allow file-write* (subpath \(quote($0))))" }
        let roomRule = mode == .safe
            ? "(deny file-write* (subpath \(quote(room))))"
            : "(deny file-write* (subpath \(quote(room + "/.git"))))"
        return (["(version 1)", "(allow default)", "(deny file-write*)",
                 "(allow file-write* (literal \"/dev/null\"))"] + clauses + [roomRule]).joined(separator: "\n")
    }

    private static func canonicalPath(_ url: URL) -> String {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path, let canonical = realpath(path, nil) else { return url.resolvingSymlinksInPath().path }
            defer { free(canonical) }
            return String(cString: canonical)
        }
    }

    private static func quote(_ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
        return "\"\(escaped)\""
    }
}
