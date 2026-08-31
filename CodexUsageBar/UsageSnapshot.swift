import Foundation

struct UsageSnapshot: Equatable {
    let buckets: [QuotaBucket]
    let accountFingerprint: String
    let rateLimitReachedType: String?
    let spendControlReached: Bool?
    let planType: String?
    let sourceLoggedAt: Date
    let updatedAt: Date
    let quotaGeneration: UInt64

    init(
        buckets: [QuotaBucket],
        accountFingerprint: String,
        rateLimitReachedType: String?,
        spendControlReached: Bool?,
        planType: String?,
        sourceLoggedAt: Date,
        updatedAt: Date,
        quotaGeneration: UInt64 = 0
    ) {
        self.buckets = buckets
        self.accountFingerprint = accountFingerprint
        self.rateLimitReachedType = rateLimitReachedType
        self.spendControlReached = spendControlReached
        self.planType = planType
        self.sourceLoggedAt = sourceLoggedAt
        self.updatedAt = updatedAt
        self.quotaGeneration = quotaGeneration
    }

    var menuBarText: String {
        guard let bucket = displayBucket else {
            return "w--"
        }
        return "w\(remainingPercent(for: bucket))"
    }

    var weekWindowLine: String {
        guard let bucket = displayBucket else {
            return "未返回可用额度窗口"
        }
        return line(for: bucket)
    }

    var windowLines: [String] {
        buckets
            .sorted { $0.duration < $1.duration }
            .map(line(for:))
    }

    var isRateLimitReached: Bool {
        rateLimitReachedType != nil
            || spendControlReached == true
            || buckets.contains { $0.usedPercent >= 100 }
    }

    private var displayBucket: QuotaBucket? {
        buckets.max { $0.duration < $1.duration }
    }

    private func line(for bucket: QuotaBucket) -> String {
        guard bucket.isValid, bucket.duration > 0 else {
            return "\(bucket.id) · 窗口数据无效"
        }
        let label = windowLabel(seconds: bucket.duration)
        let reset = Self.resetFormatter.string(from: bucket.resetAt)
        return "\(label) \(remainingPercent(for: bucket))% · \(reset)"
    }

    private func remainingPercent(for bucket: QuotaBucket) -> Int {
        Int(min(100, max(0, 100 - bucket.usedPercent)).rounded())
    }

    private func windowLabel(seconds: TimeInterval) -> String {
        let minutes = max(1, Int((seconds / 60).rounded()))
        if minutes >= 10_079 {
            return "\(max(1, Int(ceil(Double(minutes) / 10_080)))) 周"
        }
        if minutes >= 60 {
            return "\(max(1, Int(ceil(Double(minutes) / 60)))) 小时"
        }
        return "\(minutes) 分钟"
    }

    private static let resetFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter
    }()
}
