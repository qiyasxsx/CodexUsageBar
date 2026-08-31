import Foundation

struct MockUsageProvider: UsageProvider {
    func fetchUsage() async throws -> UsageSnapshot {
        try await Task.sleep(nanoseconds: 250_000_000)
        let now = Date()
        return UsageSnapshot(
            buckets: [
                QuotaBucket(
                    id: "codex.secondary",
                    windowID: "mock-week",
                    usedPercent: 68,
                    resetAt: now.addingTimeInterval(7 * 24 * 60 * 60),
                    duration: 7 * 24 * 60 * 60,
                    sourceLoggedAt: now,
                    isValid: true
                )
            ],
            accountFingerprint: "account:mock",
            rateLimitReachedType: nil,
            spendControlReached: false,
            planType: "pro",
            sourceLoggedAt: now,
            updatedAt: now
        )
    }
}
