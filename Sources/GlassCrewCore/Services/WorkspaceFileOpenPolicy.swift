import Darwin
import Foundation
import UniformTypeIdentifiers

enum WorkspaceFileOpenPolicy {
    enum Decision: Equatable {
        case open(URL)
        case reveal(URL)
        case outsideWorkspace
        case unavailable
    }

    private static let revealExtensions: Set<String> = [
        "app", "command", "tool", "action", "workflow", "appex", "scpt", "scptd", "applescript",
        "osa", "sh", "zsh", "bash", "csh", "ksh", "fish", "pkg", "mpkg", "dmg", "jar", "jnlp",
        "terminal", "webloc", "inetloc", "prefpane", "url", "alias",
    ]
    private static let revealTypes: [UTType] = [
        .application, .applicationBundle, .executable, .unixExecutable, .shellScript, .appleScript,
        .osaScript, .diskImage, .internetLocation, .aliasFile,
    ]

    static func relativeTarget(_ path: String, in directory: URL) -> URL? {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0"),
              !path.split(separator: "/").contains("..") else { return nil }
        return directory.appendingPathComponent(path)
    }

    static func decision(for target: URL, confinedTo directory: URL, in workspace: URL) -> Decision {
        guard let workspace = canonicalURL(workspace), let directory = canonicalURL(directory) else {
            return .unavailable
        }
        guard contains(directory, in: workspace) else { return .outsideWorkspace }
        guard let canonical = canonicalURL(target) else { return .unavailable }
        guard contains(canonical, in: directory) else { return .outsideWorkspace }

        var info = stat()
        guard lstat(canonical.path, &info) == 0,
              let values = try? canonical.resourceValues(forKeys: [
                  .isPackageKey, .isApplicationKey, .isAliasFileKey, .isExecutableKey, .contentTypeKey,
              ]),
              let isPackage = values.isPackage,
              let isApplication = values.isApplication,
              let isAlias = values.isAliasFile else { return .unavailable }

        let kind = info.st_mode & S_IFMT
        guard kind == S_IFDIR || kind == S_IFREG else { return .unavailable }
        if isPackage || isApplication || isAlias
            || revealExtensions.contains(canonical.pathExtension.lowercased()) { return .reveal(canonical) }
        if kind == S_IFDIR { return .open(canonical) }
        if values.contentType.map({ type in revealTypes.contains(where: { type.conforms(to: $0) }) }) == true
            || info.st_mode & (S_IXUSR | S_IXGRP | S_IXOTH) != 0 {
            return .reveal(canonical)
        }
        guard let isExecutable = values.isExecutable, values.contentType != nil else { return .unavailable }
        return isExecutable ? .reveal(canonical) : .open(canonical)
    }

    private static func canonicalURL(_ url: URL) -> URL? {
        guard url.isFileURL, let path = realpath(url.path, nil) else { return nil }
        defer { free(path) }
        return URL(fileURLWithFileSystemRepresentation: path, isDirectory: false, relativeTo: nil)
    }

    private static func contains(_ target: URL, in root: URL) -> Bool {
        // URL paths can have distinct filesystem names whose Swift Strings compare equal.
        let path = target.path.utf8
        let rootPath = root.path
        return path.elementsEqual(rootPath.utf8)
            || path.starts(with: (rootPath == "/" ? "/" : rootPath + "/").utf8)
    }
}
