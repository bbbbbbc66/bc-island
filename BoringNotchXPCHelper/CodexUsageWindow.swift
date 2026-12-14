import Foundation

struct CodexUsageWindow: Codable, Equatable, Identifiable {
    let minutes: Int
    let remainingPercent: Int
    let resetAt: Date?

    var id: Int { minutes }

    static func readResponse(_ data: Data) throws -> [Self] {
        let response = try JSONDecoder().decode(Response.self, from: data)
        guard let result = response.result,
              let snapshot = result.rateLimitsByLimitId?["codex"] ?? result.rateLimits else { return [] }

        var durations = Set<Int>()
        return [snapshot.primary, snapshot.secondary].compactMap { window in
            guard let window, let minutes = window.windowDurationMins, minutes > 0,
                  let used = window.usedPercent, used >= 0,
                  durations.insert(minutes).inserted else { return nil }
            return Self(
                minutes: minutes,
                remainingPercent: 100 - min(used, 100),
                resetAt: window.resetsAt.flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
            )
        }.sorted { $0.minutes < $1.minutes }
    }

    private struct Response: Decodable {
        let result: Result?
    }

    private struct Result: Decodable {
        let rateLimits: Snapshot?
        let rateLimitsByLimitId: [String: Snapshot]?
    }

    private struct Snapshot: Decodable {
        let primary: Window?
        let secondary: Window?
    }

    private struct Window: Decodable {
        let windowDurationMins: Int?
        let usedPercent: Int?
        let resetsAt: TimeInterval?
    }
}
