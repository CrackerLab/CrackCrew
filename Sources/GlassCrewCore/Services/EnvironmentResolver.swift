import Foundation
import CFNetwork
import Synchronization

/// Resolves user shell environment, proxy settings, and native CLI binary paths
/// while deliberately preserving default CLI home/session directories so QuotaView
/// monitors every spawned CLI natively with zero hacks.
/// Thread-safe and warmed up asynchronously off MainActor at app launch.
final class EnvironmentResolver: Sendable {
    static let shared = EnvironmentResolver()

    private let cachedEnv = Mutex<[String: String]?>(nil)
    private let warmupQueue = DispatchQueue(label: "app.glasscrew.env.resolver", qos: .utility)

    private init() {}

    /// Warms up the shell environment cache off MainActor at app launch.
    func warmUpAsync() {
        warmupQueue.async { [self] in _ = environmentOnQueue() }
    }

    var cachedCodexHome: String? {
        cachedEnv.withLock { $0?["CODEX_HOME"] } ?? ProcessInfo.processInfo.environment["CODEX_HOME"]
    }

    /// Cold callers share a single bounded login-shell probe.
    func resolvedEnvironment() -> [String: String] {
        if let cached = cachedEnv.withLock({ $0 }) { return cached }
        return warmupQueue.sync { environmentOnQueue() }
    }

    private func environmentOnQueue() -> [String: String] {
        if let cached = cachedEnv.withLock({ $0 }) { return cached }
        let computed = Self.buildEnvironment()
        cachedEnv.withLock { $0 = computed }
        return computed
    }

    static func buildEnvironment(launchEnvironment: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = launchEnvironment
        // Never inherit launcher shell's working-dir or git-repo env vars across any child CLI
        for hijacked in ["PWD", "OLDPWD", "INIT_CWD", "CDPATH", "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_PREFIX"] {
            env.removeValue(forKey: hijacked)
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        env["HOME"] = home

        // 1. Capture login shell env (for proxy vars, custom PATH, CLI keys) when launched from Finder/Dock
        let shellEnv = Self.captureShellEnvironment(environment: launchEnvironment)
        let allowedPrefixes = ["OPENAI_", "DEEPSEEK_", "ANTHROPIC_", "GEMINI_", "GOOGLE_", "CODEX_", "OPENCODE_", "AGY_", "XDG_"]
        let allowedExact: Set<String> = ["PATH", "LANG", "LC_ALL", "SSL_CERT_FILE", "NODE_EXTRA_CA_CERTS", "REQUESTS_CA_BUNDLE", "NO_PROXY", "no_proxy", "CRACKCREW_OPENCODE_PLUGINS"]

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

        // Filter after merging because login profiles can export host session variables too.
        return Subprocess.removingHostAgentEnvironment(from: env)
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
            // Automatic Codex resolution requires version checks. The runner
            // uses CodexRuntime rather than the synchronous first-path fallback.
            return nil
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

    static func captureShellEnvironment(environment: [String: String]) -> [String: String] {
        let marker = "CRACKCREW_ENV_\(UUID().uuidString)"
        let command = "/usr/bin/printf '%s\\000' '\(marker)'; /usr/bin/env -0 && exec /usr/bin/printf '%s\\000' '\(marker)'"
        let markerBytes = Data((marker + "\0").utf8)
        var data = Data()
        var environmentRange: Range<Data.Index>?
        do {
            let outputBoundary = Subprocess.OutputBoundary(budget: .milliseconds(1_800)) { environmentRange != nil }
            let execution = try Subprocess.run(executable: URL(fileURLWithPath: "/bin/zsh"),
                                            arguments: ["-lc", command], environment: environment,
                                            outputBoundary: outputBoundary, stdout: { bytes in
                guard data.count <= 512 * 1024 else { return }
                data.append(bytes)
                if let start = data.range(of: markerBytes),
                   let end = data.range(of: markerBytes, in: start.upperBound..<data.endIndex) {
                    environmentRange = start.upperBound..<end.lowerBound
                }
            })
            guard !execution.timedOut, let environmentRange else { return [:] }
            var result: [String: String] = [:]
            for record in data[environmentRange].split(separator: 0) {
                guard let idx = record.firstIndex(of: 0x3D),
                      let key = String(bytes: record[..<idx], encoding: .utf8),
                      let val = String(bytes: record[record.index(after: idx)...], encoding: .utf8) else { continue }
                result[key] = val
            }
            return result
        } catch {
            return [:]
        }
    }

    private static func readSystemProxyEnv() -> [String: String] {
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
