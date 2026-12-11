import Foundation
import Darwin

struct Subprocess {
    private static let hostAgentEnvironmentKeys = [
        "ANTIGRAVITY_AGENT", "ANTIGRAVITY_CONVERSATION_ID", "CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT",
        "CODEX_THREAD_ID", "CODEX_CI", "CODEX_SANDBOX"
    ]

    static func removingHostAgentEnvironment(from environment: [String: String]) -> [String: String] {
        var sanitized = environment
        for key in hostAgentEnvironmentKeys {
            sanitized.removeValue(forKey: key)
        }
        return sanitized
    }

    struct Result {
        // An early output return can occur before the process has an exit status.
        let status: Int32
        let timedOut: Bool
        let outputTruncated: Bool
    }

    struct OutputBoundary {
        let budget: Duration
        let isComplete: () -> Bool
    }

    private struct SignalTarget {
        let process: Process
        let pid: pid_t
        let groupID: pid_t?

        init(_ process: Process) {
            self.process = process
            pid = process.processIdentifier
            groupID = pid > 1 && getpgid(pid) == pid ? pid : nil
        }

        func send(_ signal: Int32) {
            guard pid > 1 else { return }
            let running = process.isRunning
            if let groupID {
                // The group can outlive its leader, but a reused leader PID no longer belongs to this run.
                guard running || (getpgid(pid) == -1 && errno == ESRCH) else { return }
                Darwin.kill(-groupID, signal)
            } else if running {
                Darwin.kill(pid, signal)
            }
        }
    }

    static func run(
        executable: URL,
        arguments: [String],
        directory: URL? = nil,
        environment: [String: String]? = nil,
        trustedGitIndex: URL? = nil,
        input: Data? = nil,
        timeout: Duration? = nil,
        outputBoundary: OutputBoundary? = nil,
        isCancelled: () -> Bool = { false },
        onTick: (() -> Void)? = nil,
        stdout: (Data) -> Void,
        stderr: (Data) -> Void = { _ in }
    ) throws -> Result {
        let process = Process()
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        process.executableURL = executable
        process.arguments = arguments
        let canonicalDirectory = directory?.standardizedFileURL.resolvingSymlinksInPath()
        process.currentDirectoryURL = canonicalDirectory
        var resolvedEnv = removingHostAgentEnvironment(from: environment ?? ProcessInfo.processInfo.environment)
        if let canonicalDirectory {
            resolvedEnv["PWD"] = canonicalDirectory.path
            for hijacked in ["OLDPWD", "INIT_CWD", "CDPATH", "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_PREFIX"] {
                resolvedEnv.removeValue(forKey: hijacked)
            }
            if let trustedGitIndex { resolvedEnv["GIT_INDEX_FILE"] = trustedGitIndex.path }
        }
        process.environment = resolvedEnv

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

        let clock = ContinuousClock()
        let outputDeadline = outputBoundary.map { clock.now.advanced(by: $0.budget) }
        try process.run()
        let target = SignalTarget(process)
        let deadline = timeout.map { clock.now.advanced(by: $0) }
        var killAt: ContinuousClock.Instant?
        var drainUntil: ContinuousClock.Instant?
        var timedOut = false
        var sentKill = false
        var truncated = false
        var inputOffset = 0
        var buffer = [UInt8](repeating: 0, count: 32 * 1024)

        func close(_ index: Int) {
            try? handles[index]?.close()
            handles[index] = nil
        }

        func forceStop() {
            guard !sentKill else { return }
            sentKill = true
            target.send(SIGKILL)
        }

        while true {
            let now = clock.now
            let running = process.isRunning
            var pollMS: Int32 = 40
            if let outputDeadline, running || handles[0] != nil || handles[1] != nil {
                if now >= outputDeadline {
                    forceStop()
                    return Result(status: process.isRunning ? -1 : process.terminationStatus,
                                  timedOut: true, outputTruncated: true)
                }
                pollMS = Int32(min(40, (now.duration(to: outputDeadline) / .milliseconds(1)).rounded(.up)))
            }
            if killAt == nil {
                let cancelled = isCancelled()
                timedOut = !cancelled && running && (deadline.map { now >= $0 } ?? false)
                if cancelled || timedOut {
                    target.send(SIGTERM)
                    killAt = now.advanced(by: .milliseconds(cancelled ? 1_200 : 700))
                }
            }
            if let killAt, now >= killAt { forceStop() }
            if !running {
                close(2)
                if handles[0] == nil && handles[1] == nil { break }
                if drainUntil == nil { drainUntil = now.advanced(by: .milliseconds(500)) }
                if let drainUntil, now >= drainUntil {
                    truncated = handles[0] != nil || handles[1] != nil
                    break
                }
            }

            // Both output pipes can close before Foundation reports the exit. Wait for the
            // process notification instead of polling three disabled descriptors for 40 ms.
            if handles.allSatisfy({ $0 == nil }) {
                _ = exited.wait(timeout: .now() + .milliseconds(Int(pollMS)))
                if let onTick, process.isRunning { onTick() }
                continue
            }
            var descriptors = handles.enumerated().map { index, handle in
                pollfd(fd: handle?.fileDescriptor ?? -1, events: Int16(index == 2 ? POLLOUT : POLLIN), revents: 0)
            }
            let ready = poll(&descriptors, nfds_t(descriptors.count), pollMS)
            if ready < 0 {
                let error = errno
                if error == EINTR { continue }
                forceStop()
                throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO)
            }
            for index in 0..<2 where descriptors[index].revents != 0 {
                let count = Darwin.read(descriptors[index].fd, &buffer, buffer.count)
                if count > 0 {
                    let data = Data(buffer.prefix(count))
                    if index == 0 {
                        stdout(data)
                        if let outputBoundary, outputBoundary.isComplete() {
                            return Result(status: process.isRunning ? -1 : process.terminationStatus,
                                          timedOut: false, outputTruncated: false)
                        }
                    } else {
                        stderr(data)
                    }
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
            if let onTick, process.isRunning { onTick() }
        }

        // A stopped leader may have left children behind even if they closed their pipes.
        if killAt != nil { forceStop() }
        process.waitUntilExit()
        return Result(status: process.terminationStatus, timedOut: timedOut, outputTruncated: truncated)
    }
}
