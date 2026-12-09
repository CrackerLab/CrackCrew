import Foundation
import CFNetwork

/// Resolves user shell environment, proxy settings, and native CLI binary paths
/// while deliberately preserving default CLI home/session directories so QuotaView
/// monitors every spawned CLI natively with zero hacks.
/// Thread-safe and warmed up asynchronously off MainActor at app launch.
final class EnvironmentResolver: @unchecked Sendable {
    static let shared = EnvironmentResolver()

    private let lock = NSLock()
    private var cachedEnv: [String: String]?
    private var isWarmingUp = false
    private let warmupQueue = DispatchQueue(label: "app.glasscrew.env.resolver", qos: .utility)

    private init() {}

    /// Warms up the shell environment cache off MainActor at app launch.
    func warmUpAsync() {
        lock.lock()
        let alreadyReady = cachedEnv != nil || isWarmingUp
        if !alreadyReady { isWarmingUp = true }
        lock.unlock()
        guard !alreadyReady else { return }

        warmupQueue.async { [self] in
            let computed = buildEnvironment()
            lock.lock()
            cachedEnv = computed
            isWarmingUp = false
            lock.unlock()
        }
    }

    /// Returns cached environment immediately if warmed up; otherwise computes synchronously
    /// (always invoked on a background queue by CLIRunner, never on MainActor).
    func resolvedEnvironment() -> [String: String] {
        lock.lock()
        if let cached = cachedEnv {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let computed = buildEnvironment()
        lock.lock()
        cachedEnv = computed
        isWarmingUp = false
        lock.unlock()
        return computed
    }

    private func buildEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        // Never inherit launcher shell's working-dir or git-repo env vars across any child CLI
        for hijacked in ["PWD", "OLDPWD", "INIT_CWD", "CDPATH", "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_PREFIX"] {
            env.removeValue(forKey: hijacked)
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        env["HOME"] = home

        // 1. Capture login shell env (for proxy vars, custom PATH, CLI keys) when launched from Finder/Dock
        let shellEnv = captureShellEnvironment()
        let allowedPrefixes = ["OPENAI_", "DEEPSEEK_", "ANTHROPIC_", "GEMINI_", "GOOGLE_", "CODEX_", "OPENCODE_", "AGY_", "XDG_"]
        let allowedExact: Set<String> = ["PATH", "LANG", "LC_ALL", "SSL_CERT_FILE", "NODE_EXTRA_CA_CERTS", "REQUESTS_CA_BUNDLE", "NO_PROXY", "no_proxy"]

        for (key, value) in shellEnv {
            let upper = key.uppercased()
            if allowedExact.contains(key)
                || upper.contains("PROXY")
                || upper.hasSuffix("_API_KEY")
                || allowedPrefixes.contains(where: { upper.hasPrefix($0) }) {
                env[key] = value
            }
        }

        // 2. Ensure standard user & Homebrew CLI paths are always present
        let requiredPaths = [
            "\(home)/.local/bin",
            "\(home)/.opencode/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin"
        ]
        let existingPath = env["PATH"] ?? ""
        var mergedPaths = requiredPaths
        for segment in existingPath.split(separator: ":").map(String.init) {
            if !mergedPaths.contains(segment) {
                mergedPaths.append(segment)
            }
        }
        env["PATH"] = mergedPaths.joined(separator: ":")

        // 3. Fallback to macOS system proxy settings if shell didn't export HTTP_PROXY
        if env["HTTP_PROXY"] == nil && env["http_proxy"] == nil && env["ALL_PROXY"] == nil {
            let systemProxies = readSystemProxyEnv()
            for (k, v) in systemProxies {
                env[k] = v
            }
        }

        // 4. Clean locale for UTF-8 Chinese output
        if env["LANG"] == nil { env["LANG"] = "en_US.UTF-8" }
        if env["LC_ALL"] == nil { env["LC_ALL"] = "en_US.UTF-8" }
        env["NO_COLOR"] = "1"
        env["TERM"] = "dumb"

        return env
    }

    func resolveBinary(for driver: DriverType, overridePath: String) -> String? {
        let trimmed = overridePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let expanded = (trimmed as NSString).expandingTildeInPath
            if FileManager.default.isExecutableFile(atPath: expanded) {
                return expanded
            }
        }

        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates: [String]
        switch driver {
        case .agyCLI:
            candidates = ["\(home)/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
        case .codexCLI:
            candidates = ["\(home)/.local/bin/codex", "/opt/homebrew/bin/codex", "/usr/local/bin/codex"]
        case .opencodeCLI:
            candidates = ["\(home)/.opencode/bin/opencode", "\(home)/.local/bin/opencode", "/opt/homebrew/bin/opencode", "/usr/local/bin/opencode"]
        case .customCLI, .openAIAPI:
            return nil
        }

        for path in candidates {
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }

    private func captureShellEnvironment() -> [String: String] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", "env"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            let deadline = Date().addingTimeInterval(1.8)
            while process.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if process.isRunning {
                process.terminate()
                return [:]
            }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            guard let text = String(data: data, encoding: .utf8) else { return [:] }
            var result: [String: String] = [:]
            for line in text.split(separator: "\n") {
                if let idx = line.firstIndex(of: "=") {
                    let key = String(line[..<idx])
                    let val = String(line[line.index(after: idx)...])
                    result[key] = val
                }
            }
            return result
        } catch {
            return [:]
        }
    }

    private func readSystemProxyEnv() -> [String: String] {
        guard let proxySettings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else {
            return [:]
        }
        var out: [String: String] = [:]
        if let httpEnabled = proxySettings[kCFNetworkProxiesHTTPEnable as String] as? Int, httpEnabled == 1,
           let host = proxySettings[kCFNetworkProxiesHTTPProxy as String] as? String,
           let port = proxySettings[kCFNetworkProxiesHTTPPort as String] as? Int {
            let url = "http://\(host):\(port)"
            out["HTTP_PROXY"] = url
            out["http_proxy"] = url
        }
        if let httpsEnabled = proxySettings[kCFNetworkProxiesHTTPSEnable as String] as? Int, httpsEnabled == 1,
           let host = proxySettings[kCFNetworkProxiesHTTPSProxy as String] as? String,
           let port = proxySettings[kCFNetworkProxiesHTTPSPort as String] as? Int {
            let url = "http://\(host):\(port)"
            out["HTTPS_PROXY"] = url
            out["https_proxy"] = url
        }
        if let socksEnabled = proxySettings[kCFNetworkProxiesSOCKSEnable as String] as? Int, socksEnabled == 1,
           let host = proxySettings[kCFNetworkProxiesSOCKSProxy as String] as? String,
           let port = proxySettings[kCFNetworkProxiesSOCKSPort as String] as? Int {
            let url = "socks5://\(host):\(port)"
            out["ALL_PROXY"] = url
            out["all_proxy"] = url
        }
        return out
    }
}
