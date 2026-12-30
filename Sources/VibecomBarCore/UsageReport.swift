import Foundation

public struct UsageReport: Sendable {
    public enum Dimension: String, CaseIterable, Sendable {
        case project = "Projects", folder = "Folders", model = "Models", effort = "Effort"
    }

    public struct Group: Hashable, Sendable {
        public let project, folder, model, effort: String
        public subscript(dimension: Dimension) -> String {
            switch dimension {
            case .project: project
            case .folder: folder
            case .model: model
            case .effort: effort
            }
        }
    }

    public struct Volume: Sendable {
        public private(set) var total = 0
        public private(set) var cached = 0
        public private(set) var output = 0
        public var fresh: Int { total - cached }
        public func count(_ excludeCache: Bool) -> Int { excludeCache ? fresh : total }
        mutating func merge(_ other: Volume) {
            total += other.total
            cached += other.cached
            output += other.output
        }
    }

    public struct Row: Sendable, Identifiable {
        public let id: String
        public var volume = Volume()
        public var groups: [Group: Volume] = [:]
    }

    private var roots: [String: String] = [:]
    private var groups: [Group: Volume] = [:]
    public private(set) var volume = Volume()

    mutating func add(_ event: TokenEvent) {
        guard event.usage.total > 0 else { return }
        let folder = event.folder ?? "Unknown"
        if roots[folder] == nil { roots[folder] = Self.project(folder) }
        let group = Group(project: roots[folder] ?? folder, folder: folder,
                          model: event.model ?? "Unknown", effort: event.effort ?? "Unknown")
        let amount = Volume(total: event.usage.total, cached: event.usage.cacheReadTokens,
                            output: event.usage.outputTokens)
        groups[group, default: Volume()].merge(amount)
        volume.merge(amount)
    }

    public func rows(_ dimension: Dimension, excludeCache: Bool = false) -> [Row] {
        var rows: [String: Row] = [:]
        for (group, amount) in groups {
            let key = group[dimension]
            rows[key, default: Row(id: key)].volume.merge(amount)
            rows[key]?.groups[group] = amount
        }
        return rows.values.sorted {
            let a = $0.volume.count(excludeCache), b = $1.volume.count(excludeCache)
            return a == b ? $0.id < $1.id : a > b
        }
    }

    // Resolve once per distinct working directory, only when viewing the report.
    private static func project(_ folder: String) -> String {
        let home = NSHomeDirectory()
        guard folder.hasPrefix(home + "/") else { return folder }
        var path = folder
        while path.hasPrefix(home + "/") {
            let marker = path + "/.git"
            var directory: ObjCBool = false
            if FileManager.default.fileExists(atPath: marker, isDirectory: &directory) {
                if !directory.boolValue,
                   let attributes = try? FileManager.default.attributesOfItem(atPath: marker),
                   attributes[.type] as? FileAttributeType == .typeRegular,
                   let size = attributes[.size] as? Int, size < 8192,
                   let line = try? String(contentsOfFile: marker, encoding: .utf8),
                   line.hasPrefix("gitdir: "), let end = line.range(of: "/.git/worktrees/") {
                    return String(line[..<end.lowerBound].dropFirst(8))
                }
                return path
            }
            path = (path as NSString).deletingLastPathComponent
        }
        return folder
    }
}

extension UsageReport {
    /// Base advice on work other than cache hits, regardless of the ranking toggle.
    public var suggestion: String? {
        guard let (group, amount) = groups.max(by: { $0.value.fresh < $1.value.fresh }),
              amount.fresh > 0 else { return nil }
        let folder = group.folder == NSHomeDirectory() ? "~" : (group.folder as NSString).lastPathComponent
        let detail = "\(folder) · \(group.model) · \(group.effort) used \(UsageFormatter.tokens(amount.fresh)) tokens excluding cache reads."
        if ["high", "xhigh", "max", "extra_high"].contains(group.effort) {
            return detail + " Try medium effort for routine edits here and compare retries before changing defaults."
        }
        if amount.output > amount.fresh / 2 {
            return detail + " Try shorter responses and request only the changed sections."
        }
        return detail + " Narrow file searches and trim long command output before adding it to context."
    }
}
