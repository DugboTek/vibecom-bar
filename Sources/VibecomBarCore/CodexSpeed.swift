import Foundation

/// Line-level edits to `~/.codex/config.toml` for the two keys Fast mode
/// needs: top-level `service_tier = "fast"` and `[features] fast_mode = true`.
/// Everything else in the file is left byte-for-byte as it was, comments and
/// ordering included; a TOML round trip would reformat the user's config.
public enum CodexConfigText {
    public struct Values: Equatable, Sendable {
        /// The raw value text after `=`, e.g. `"default"`. Nil when absent.
        public var serviceTier: String?
        public var fastModeFeature: String?
    }

    public static func values(in text: String) -> Values {
        let lines = text.components(separatedBy: "\n")
        var values = Values()
        var table: String?
        for line in lines {
            if let header = tableHeader(line) {
                table = header
                continue
            }
            guard let (key, value) = assignment(line) else { continue }
            if table == nil, key == "service_tier" { values.serviceTier = value }
            if table == nil, key == "features.fast_mode" { values.fastModeFeature = value }
            if table == "features", key == "fast_mode" { values.fastModeFeature = value }
        }
        return values
    }

    /// Returns the text with each key set to its value; a nil value removes
    /// the key. Keys are replaced in place, or added where Codex expects them.
    public static func setting(_ target: Values, in text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        lines = set(key: "service_tier", table: nil, value: target.serviceTier, in: lines)
        lines = set(key: "fast_mode", table: "features", value: target.fastModeFeature, in: lines)
        return lines.joined(separator: "\n")
    }

    private static func set(key: String, table: String?, value: String?, in input: [String]) -> [String] {
        var lines = input
        var current: String?
        var found: Int?
        var tableEnd: Int?
        var tableStart: Int?
        var firstHeader: Int?
        for (index, line) in lines.enumerated() {
            if let header = tableHeader(line) {
                if firstHeader == nil { firstHeader = index }
                if current == table, table != nil, tableEnd == nil { tableEnd = index }
                current = header
                if header == table { tableStart = index }
                continue
            }
            guard let (lineKey, _) = assignment(line) else { continue }
            let dotted = table.map { "\($0).\(key)" }
            if current == table, lineKey == key { found = index }
            if current == nil, let dotted, lineKey == dotted { found = index }
        }
        if table != nil, tableStart != nil, tableEnd == nil { tableEnd = lines.count }

        if let found {
            if let value {
                let indent = lines[found].prefix { $0 == " " || $0 == "\t" }
                let keyText = lines[found].trimmingCharacters(in: .whitespaces)
                    .split(separator: "=", maxSplits: 1).first.map {
                        $0.trimmingCharacters(in: .whitespaces)
                    } ?? key
                lines[found] = "\(indent)\(keyText) = \(value)"
            } else {
                lines.remove(at: found)
                if table != nil, let start = tableStart, isEmptyTable(at: start, in: lines) {
                    // The table only held this key (Vibecom added it); drop it too.
                    var end = start + 1
                    while end < lines.count, tableHeader(lines[end]) == nil,
                        lines[end].trimmingCharacters(in: .whitespaces).isEmpty
                    {
                        end += 1
                    }
                    var begin = start
                    if begin > 0, lines[begin - 1].trimmingCharacters(in: .whitespaces).isEmpty {
                        begin -= 1
                    }
                    lines.removeSubrange(begin..<end)
                    // Keep the file ending in a newline.
                    if let last = lines.last, !last.isEmpty { lines.append("") }
                }
            }
            return lines
        }
        guard let value else { return lines }
        let newLine = "\(key) = \(value)"
        if let table {
            if let tableStart, let tableEnd {
                // After the table's last non-blank line.
                var insertAt = tableEnd
                while insertAt > tableStart + 1,
                    lines[insertAt - 1].trimmingCharacters(in: .whitespaces).isEmpty
                {
                    insertAt -= 1
                }
                lines.insert(newLine, at: insertAt)
            } else {
                while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
                    lines.removeLast()
                }
                lines += ["", "[\(table)]", newLine, ""]
            }
        } else {
            // Top-level keys must come before the first table header.
            var insertAt = firstHeader ?? lines.count
            while insertAt > 0, lines[insertAt - 1].trimmingCharacters(in: .whitespaces).isEmpty {
                insertAt -= 1
            }
            lines.insert(newLine, at: insertAt)
        }
        return lines
    }

    /// True when the table at `start` has no keys before the next header.
    static func isEmptyTable(at start: Int, in lines: [String]) -> Bool {
        for line in lines[(start + 1)...] {
            if tableHeader(line) != nil { return true }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty, !trimmed.hasPrefix("#") { return false }
        }
        return true
    }

    static func tableHeader(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("["), !trimmed.hasPrefix("[[") else { return nil }
        guard let close = trimmed.firstIndex(of: "]") else { return nil }
        return trimmed[trimmed.index(after: trimmed.startIndex)..<close]
            .trimmingCharacters(in: .whitespaces)
    }

    static func assignment(_ line: String) -> (String, String)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.hasPrefix("#"), let equals = trimmed.firstIndex(of: "=") else { return nil }
        let key = trimmed[..<equals].trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty, key.allSatisfy({ $0.isLetter || $0.isNumber || "_-.".contains($0) })
        else { return nil }
        var value = trimmed[trimmed.index(after: equals)...].trimmingCharacters(in: .whitespaces)
        if !value.hasPrefix("\""), let hash = value.firstIndex(of: "#") {
            value = value[..<hash].trimmingCharacters(in: .whitespaces)
        }
        return (key, value)
    }
}

/// What Vibecom changed in the Codex config, so it can put it back exactly
/// and can tell when the user has changed it since.
public struct CodexSpeedState: Codable, Equatable, Sendable {
    public var managing = false
    public var originalServiceTier: String?
    public var originalFastModeFeature: String?
    /// Set when the user changed `service_tier` themselves. Pacing then
    /// leaves the setting alone until it is switched off and on again.
    public var pausedForUser = false

    public init() {}
}

public enum CodexSpeedChange: Equatable, Sendable {
    case unchanged
    case enabledFast
    case restored
    /// The user changed `service_tier` themselves; Vibecom stopped managing it.
    case userTookOver(String?)
}

/// Turns Fast mode on or off for new Codex sessions by editing config.toml.
/// Running sessions keep the speed they started with.
public struct CodexSpeedController: Sendable {
    public static let fastTier = "\"fast\""
    public static let featureOn = "true"

    private let files: FileStore
    private let configURL: URL

    public init(files: FileStore, configURL: URL) {
        self.files = files
        self.configURL = configURL
    }

    public static var defaultConfigURL: URL {
        let home = ProcessInfo.processInfo.environment["CODEX_HOME"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        } ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)
        return home.appendingPathComponent("config.toml")
    }

    public func apply(fast: Bool, state: inout CodexSpeedState) throws -> CodexSpeedChange {
        guard !state.pausedForUser else { return .unchanged }
        let text = (try files.read(configURL)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let current = CodexConfigText.values(in: text)

        if state.managing {
            guard current.serviceTier == Self.fastTier else {
                // Someone else set it; leave their choice alone.
                state = CodexSpeedState()
                state.pausedForUser = true
                return .userTookOver(current.serviceTier)
            }
            guard !fast else { return .unchanged }
            var restored = current
            restored.serviceTier = state.originalServiceTier
            restored.fastModeFeature = state.originalFastModeFeature
            try write(CodexConfigText.setting(restored, in: text))
            state = CodexSpeedState()
            return .restored
        }

        guard fast, current.serviceTier != Self.fastTier else { return .unchanged }
        var updated = current
        updated.serviceTier = Self.fastTier
        updated.fastModeFeature = Self.featureOn
        try write(CodexConfigText.setting(updated, in: text))
        state.managing = true
        state.originalServiceTier = current.serviceTier
        state.originalFastModeFeature = current.fastModeFeature
        return .enabledFast
    }

    private func write(_ text: String) throws {
        try files.write(Data(text.utf8), to: configURL)
    }
}
