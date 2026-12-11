import Foundation

enum OpenCodeHeadlessPermission {
    private enum Action: String, Encodable {
        case allow, deny

        init(_ input: Any) {
            self = (input as? String)?.lowercased() == "allow" ? .allow : .deny
        }
    }

    private enum Rule {
        case action(Action)
        case patterns([String: Action])

        init(_ input: Any, patternOrder: [String] = []) {
            if let input = input as? [String: Any] {
                var patterns = input.mapValues(Action.init)
                if patterns["*"] == .deny, let wildcard = patternOrder.firstIndex(of: "*") {
                    // Moving a late denying fallback to the front must not revive earlier allows.
                    for key in patternOrder.prefix(upTo: wildcard) where patterns[key] == .allow {
                        patterns.removeValue(forKey: key)
                    }
                }
                self = .patterns(patterns)
            } else {
                self = .action(Action(input))
            }
        }

        var fallback: Action? {
            switch self {
            case .action(let action): action
            case .patterns(let patterns): patterns["*"]
            }
        }

        var specifics: [String: Action] {
            guard case .patterns(var patterns) = self else { return [:] }
            patterns.removeValue(forKey: "*")
            return patterns
        }
    }

    static func environmentValue(
        mode: ExecutionPermissionMode,
        workingDirectory: URL,
        existingValue: String?
    ) -> String? {
        var custom: [String: Rule] = [:]
        var inputOrder = InputOrder()
        if let existingValue,
           let input = try? JSONSerialization.jsonObject(with: Data(existingValue.utf8), options: .fragmentsAllowed) {
            if let rules = input as? [String: Any] {
                inputOrder = InputOrder(existingValue)
                for (key, rule) in rules { custom[key] = Rule(rule, patternOrder: inputOrder.patterns[key] ?? []) }
                if custom["*"]?.fallback == .deny, let wildcard = inputOrder.permissions.firstIndex(of: "*") {
                    for key in inputOrder.permissions.prefix(upTo: wildcard) { custom.removeValue(forKey: key) }
                }
            } else if input is String {
                custom["*"] = Rule(input)
            }
        }
        let global = custom["*"]
        let fallback = global?.fallback ?? .allow
        let external = preservingScopedDenials(in: custom.removeValue(forKey: "external_directory"), global: global)
        let read = preservingScopedDenials(in: custom.removeValue(forKey: "read"), global: global)

        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        func token<T: Encodable>(_ value: T) throws -> String {
            String(decoding: try encoder.encode(value), as: UTF8.self)
        }
        func object(_ members: [(String, String)]) throws -> String {
            "{" + (try members.map { try token($0.0) + ":" + $0.1 }).joined(separator: ",") + "}"
        }
        func patterns(_ entries: [(String, Action)]) throws -> String {
            try object(entries.map { ($0.0, try token($0.1)) })
        }
        func value(_ rule: Rule, key: String) throws -> String {
            switch rule {
            case .action(let action): try token(action)
            case .patterns(let entries):
                try patterns(orderedRules(entries, fallback: fallback, preferredOrder: inputOrder.patterns[key] ?? []))
            }
        }

        do {
            let controlled = ["question", "plan_enter", "plan_exit", "doom_loop"] + (mode == .safe ? ["edit"] : [])
            var members: [(String, String)] = []
            if let wildcard = custom.removeValue(forKey: "*") {
                members.append(("*", try value(wildcard, key: "*")))
            }
            let observed = Set(inputOrder.permissions)
            let order = inputOrder.permissions + custom.keys.filter { !observed.contains($0) }.sorted()
            for key in order where !controlled.contains(key) {
                if let rule = custom[key] { members.append((key, try value(rule, key: key))) }
            }
            members.append(("read", try patterns(readRules(read, fallback: fallback))))
            let externalValue: String
            if mode == .turbo, external?.specifics.isEmpty != false {
                externalValue = try token(external?.fallback ?? fallback)
            } else {
                externalValue = try patterns(externalRules(external, mode: mode, directory: workingDirectory, fallback: fallback))
            }
            members.append(("external_directory", externalValue))
            for key in controlled { members.append((key, try token(Action.deny))) }
            return try object(members)
        } catch {
            return nil
        }
    }

    private static func orderedRules(
        _ entries: [String: Action], fallback: Action, preferredOrder: [String]
    ) -> [(String, Action)] {
        let orderedKeys = Set(preferredOrder)
        let custom = preferredOrder.compactMap { key in
            key == "*" ? nil : entries[key].map { (key, $0) }
        }
        return [("*", entries["*"] ?? fallback)] + custom
            + orderedSpecifics(entries.filter { !orderedKeys.contains($0.key) })
    }

    private static func orderedSpecifics(_ entries: [String: Action]) -> [(String, Action)] {
        // JSON decoding discards object order. When custom allows overlap custom denies, keep the tighter outcome.
        entries.filter { $0.key != "*" }.sorted {
            $0.value == $1.value ? $0.key < $1.key : $0.value == .allow
        }.map { ($0.key, $0.value) }
    }

    private static func readRules(_ custom: Rule?, fallback: Action) -> [(String, Action)] {
        let wildcard = custom?.fallback ?? fallback
        let specifics = custom?.specifics ?? [:]
        var entries: [(String, Action)] = [("*", wildcard)]
        let protected: Set<String> = ["*.env", "*.env.*", "*.env.example"]
        entries += orderedSpecifics(specifics.filter { !protected.contains($0.key) && $0.value == .allow })
        entries += [("*.env", .deny), ("*.env.*", .deny)]
        entries.append(("*.env.example", specifics["*.env.example"] ?? wildcard))
        entries += orderedSpecifics(specifics.filter { !protected.contains($0.key) && $0.value == .deny })
        return entries
    }

    private static func preservingScopedDenials(in exact: Rule?, global: Rule?) -> Rule? {
        let denials = global?.specifics.filter { $0.value == .deny } ?? [:]
        guard !denials.isEmpty else { return exact }
        var patterns = exact?.specifics ?? [:]
        patterns.merge(denials) { _, deny in deny }
        patterns["*"] = exact?.fallback
        return .patterns(patterns)
    }

    private static func externalRules(
        _ custom: Rule?,
        mode: ExecutionPermissionMode,
        directory: URL,
        fallback: Action
    ) -> [(String, Action)] {
        let wildcard = custom?.fallback ?? fallback
        let specifics = custom?.specifics ?? [:]
        if mode == .turbo {
            return [("*", wildcard)] + orderedSpecifics(specifics)
        }
        let roots = referenceRoots(for: directory)
        var permitted: [String: Action] = [:]
        if wildcard == .allow {
            for root in roots {
                permitted[root + "/*"] = .allow
                permitted[root + "/**"] = .allow
            }
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for (pattern, action) in specifics {
            if action == .deny {
                permitted[pattern] = action
            } else {
                let anchored = pattern.hasPrefix("~/") ? home + String(pattern.dropFirst()) :
                    pattern.hasPrefix("$HOME/") ? home + String(pattern.dropFirst(5)) : pattern
                guard !anchored.contains("\\"), !anchored.split(separator: "/").contains("..") else { continue }
                if roots.contains(where: { anchored.hasPrefix($0 + "/") }) {
                    permitted[anchored] = action
                }
            }
        }
        return [("*", .deny)] + orderedSpecifics(permitted)
    }

    private static func referenceRoots(for directory: URL) -> [String] {
        let room = directory.standardizedFileURL.resolvingSymlinksInPath()
        let parent = room.deletingLastPathComponent()
        let candidates = parent.lastPathComponent == "Tasks" ? [room, parent.deletingLastPathComponent()] : [room]
        return candidates.map(\.path).filter { path in
            path != "/" && !path.isEmpty && !path.contains(where: { "*?\\".contains($0) })
        }.sorted()
    }

    private struct InputOrder {
        var permissions: [String] = []
        var patterns: [String: [String]] = [:]

        init() {}

        init(_ validatedJSON: String) {
            // Foundation validates/decodes values; scan only member names to retain the source order it discards.
            let source = validatedJSON as NSString
            let expression = try? NSRegularExpression(pattern: #""(?:[^"\\]|\\.)*"|[{}\[\]:]"#)
            let tokens = expression?.matches(in: validatedJSON, range: NSRange(location: 0, length: source.length)) ?? []
            var depth = 0
            var permission: String?
            let decoder = JSONDecoder()
            for (index, match) in tokens.enumerated() {
                let token = source.substring(with: match.range)
                switch token {
                case "{", "[": depth += 1
                case "}", "]": depth -= 1
                default:
                    guard (depth == 1 || depth == 2), token.first == "\"",
                          index + 1 < tokens.count, source.substring(with: tokens[index + 1].range) == ":",
                          let key = try? decoder.decode(String.self, from: Data(token.utf8)) else { continue }
                    if depth == 1 {
                        permission = key
                        if !permissions.contains(key) { permissions.append(key) }
                    } else if let permission, !patterns[permission, default: []].contains(key) {
                        patterns[permission, default: []].append(key)
                    }
                }
            }
        }
    }
}
