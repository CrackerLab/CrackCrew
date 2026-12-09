import Foundation
import Darwin

struct Subprocess {
    struct Result {
        let status: Int32
        let timedOut: Bool
        let outputTruncated: Bool
    }

    static func run(
        executable: URL,
        arguments: [String],
        directory: URL? = nil,
        environment: [String: String]? = nil,
        input: Data? = nil,
        timeout: Duration? = nil,
        onLaunch: (Process) -> Void = { _ in },
        stdout: (Data) -> Void,
        stderr: (Data) -> Void = { _ in }
    ) throws -> Result {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let canonicalDirectory = directory?.standardizedFileURL.resolvingSymlinksInPath()
        process.currentDirectoryURL = canonicalDirectory
        if let canonicalDirectory {
            var resolvedEnv = environment ?? ProcessInfo.processInfo.environment
            resolvedEnv["PWD"] = canonicalDirectory.path
            for hijacked in ["OLDPWD", "INIT_CWD", "CDPATH", "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_PREFIX"] {
                resolvedEnv.removeValue(forKey: hijacked)
            }
            process.environment = resolvedEnv
        } else {
            process.environment = environment
        }

        let out = Pipe()
        let err = Pipe()
        let inputPipe = input == nil ? nil : Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = inputPipe.map { $0 as Any } ?? FileHandle.nullDevice

        var handles: [FileHandle?] = [out.fileHandleForReading, err.fileHandleForReading, inputPipe?.fileHandleForWriting]
        defer { handles.compactMap { $0 }.forEach { try? $0.close() } }
        for handle in handles.compactMap({ $0 }) {
            let fd = handle.fileDescriptor
            let flags = fcntl(fd, F_GETFL)
            guard flags != -1, fcntl(fd, F_SETFL, flags | O_NONBLOCK) != -1 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        if let writer = handles[2] {
            guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }

        try process.run()
        onLaunch(process)
        let clock = ContinuousClock()
        let deadline = timeout.map { clock.now.advanced(by: $0) }
        var killAt: ContinuousClock.Instant?
        var drainUntil: ContinuousClock.Instant?
        var timedOut = false
        var truncated = false
        var inputOffset = 0
        var buffer = [UInt8](repeating: 0, count: 32 * 1024)

        func close(_ index: Int) {
            try? handles[index]?.close()
            handles[index] = nil
        }

        while process.isRunning || handles[0] != nil || handles[1] != nil {
            let now = clock.now
            if process.isRunning {
                if let deadline, now >= deadline, !timedOut {
                    timedOut = true
                    signal(process, SIGTERM)
                    killAt = now.advanced(by: .milliseconds(700))
                }
                if let killAt, now >= killAt { signal(process, SIGKILL) }
            } else {
                close(2)
                if drainUntil == nil { drainUntil = now.advanced(by: .milliseconds(500)) }
                if let drainUntil, now >= drainUntil {
                    truncated = handles[0] != nil || handles[1] != nil
                    break
                }
            }

            var descriptors = handles.enumerated().map { index, handle in
                pollfd(fd: handle?.fileDescriptor ?? -1, events: Int16(index == 2 ? POLLOUT : POLLIN), revents: 0)
            }
            let ready = poll(&descriptors, nfds_t(descriptors.count), 40)
            if ready < 0 {
                if errno == EINTR { continue }
                signal(process, SIGKILL)
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            for index in 0..<2 where descriptors[index].revents != 0 {
                let count = Darwin.read(descriptors[index].fd, &buffer, buffer.count)
                if count > 0 {
                    let data = Data(buffer.prefix(count))
                    if index == 0 { stdout(data) } else { stderr(data) }
                } else if count == 0 || (errno != EAGAIN && errno != EINTR) {
                    close(index)
                }
            }
            if descriptors[2].revents != 0, let input {
                if inputOffset == input.count {
                    close(2)
                } else {
                    let count = input.withUnsafeBytes { bytes in
                        Darwin.write(descriptors[2].fd, bytes.baseAddress! + inputOffset, min(32 * 1024, bytes.count - inputOffset))
                    }
                    if count > 0 { inputOffset += count }
                    if inputOffset == input.count || (count < 0 && errno != EAGAIN && errno != EINTR) { close(2) }
                }
            }
        }

        process.waitUntilExit()
        return Result(status: process.terminationStatus, timedOut: timedOut, outputTruncated: truncated)
    }

    static func signal(_ process: Process, _ signal: Int32) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        guard pid > 0 else { return }
        Darwin.kill(getpgid(pid) == pid ? -pid : pid, signal)
    }
}
