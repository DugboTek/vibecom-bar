import Foundation

/// Quota values exported by the Pi usage extension. This file contains no
/// account credentials; Pi makes the provider request and writes this snapshot.
struct GeminiQuotaSnapshot: Decodable, Equatable {
    struct ModelShare: Decodable, Equatable, Identifiable {
        let label: String
        let value: String
        var id: String { label }
    }

    let provider: String
    let plan: String
    let fetchedAt: Double
    let usedPercent: Double
    let resetAt: Double?
    let modelShares: [ModelShare]

    var remainingPercent: Double { max(0, min(100, 100 - usedPercent)) }
    var updatedAt: Date { Date(timeIntervalSince1970: fetchedAt / 1_000) }
    var resetsAt: Date? { resetAt.map { Date(timeIntervalSince1970: $0 / 1_000) } }

    static func read() -> GeminiQuotaSnapshot? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".pi/agent/vibecom-google-ai-ultra-usage.json")
        guard let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(GeminiQuotaSnapshot.self, from: data),
              snapshot.provider == "google-ai-ultra",
              (0...100).contains(snapshot.usedPercent)
        else { return nil }
        return snapshot
    }
}
