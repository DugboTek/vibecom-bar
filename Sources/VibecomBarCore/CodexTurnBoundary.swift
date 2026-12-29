import Foundation

/// A bounded read of the same Codex transcript the conversation resumes from.
/// It carries no prompt or answer text out of the reader.
public enum CodexTurnBoundary {
    public struct Completion: Equatable {
        public let at: Date
        public let size: UInt64
        public let modifiedAt: Date
    }

    public static func transcript(for sessionID: String, in home: URL) -> URL? {
        guard UUID(uuidString: sessionID) != nil else { return nil }
        let suffix = "-\(sessionID.lowercased()).jsonl"
        guard let paths = FileManager.default.enumerator(
            at: home.appendingPathComponent("sessions"), includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles])
        else { return nil }
        var match: URL?
        for case let path as URL in paths where path.lastPathComponent.lowercased().hasSuffix(suffix) {
            guard match == nil else { return nil }
            guard (try? path.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            else { continue }
            match = path
        }
        return match
    }

    public static func completion(in transcript: URL, after boundary: Date) -> Completion? {
        func stamp() -> (size: UInt64, modifiedAt: Date)? {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: transcript.path),
                attrs[.type] as? FileAttributeType == .typeRegular,
                let size = attrs[.size] as? UInt64, let modifiedAt = attrs[.modificationDate] as? Date
            else { return nil }
            return (size, modifiedAt)
        }
        guard let before = stamp(), let handle = try? FileHandle(forReadingFrom: transcript)
        else { return nil }
        defer { try? handle.close() }
        let limit: UInt64 = 512 * 1024
        let offset = before.size > limit ? before.size - limit : 0
        guard (try? handle.seek(toOffset: offset)) != nil,
            let data = try? handle.read(upToCount: Int(before.size - offset)), data.last == 10,
            let after = stamp(), before == after
        else { return nil }
        let lines = data.split(separator: 10)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for line in (offset == 0 ? lines[...] : lines.dropFirst()).reversed() {
            guard let record = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any]
            else { return nil }
            guard record["type"] as? String == "event_msg",
                let event = record["payload"] as? [String: Any], let kind = event["type"] as? String
            else { continue }
            if ["task_started", "user_message", "turn_started"].contains(kind) { return nil }
            guard ["task_complete", "turn_aborted"].contains(kind) else { continue }
            guard let timestamp = record["timestamp"] as? String,
                let at = formatter.date(from: timestamp) ?? ISO8601DateFormatter().date(from: timestamp),
                at > boundary
            else { return nil }
            return Completion(at: at, size: after.size, modifiedAt: after.modifiedAt)
        }
        return nil
    }
}
